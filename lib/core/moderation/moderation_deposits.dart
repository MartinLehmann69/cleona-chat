/// The own objects of the moderation channel on their way out (v4_2 §16.0,
/// §16.4 "Reports", §16.5 "Feed-in"; plan S444 K3, step S4).
///
/// Two ways out, as §16.5 "Feed-in" (1) separates them:
///
///   * FED IN — a report, a consumption object or a vote rides whole in the
///     cover stream (`ModerationCover.feedIn`). Of these
///     only the REPORT is followed further: "The reporter's device keeps its
///     report and feeds it in again at the edges of §16.0 until it has heard
///     its identifier named by two other nodes" (§16.4 "Reports"). The
///     other kinds are not followed — the cover stream keeps its own entry
///     ("waiting" and 24 hours after the release, `cover_moderation.dart`).
///   * DEPOSITED — every other kind built on this device (registration, its
///     renewal or change included, D-212; directory entry, resolution
///     object, objection, appeal, case, case head, verdict, closure,
///     tombstone, temp-hide object, quorum proof, plausibility case and
///     verdict) goes to the transport at once (`0x90`), unbundled, and
///     again at every edge until two holders acknowledged it — the pattern
///     of §16.7 (`SystemChannelHub`). The deposit itself (the transport's
///     repeats on silence, the `0x99` attestations) belongs to the transport.
///     An edge met while a deposit runs is not lost: that run asked the
///     holders known when it began, so ONE more follows it.
///
/// One row per followed object in the device database
/// ([DeviceStore.areaModerationOwn]), written when it changes; a row goes
/// once the object is through (two other namers, two acknowledgements) or
/// once this device no longer holds it (retired, §16.4 "Procedure
/// duration"). No clock (CLAUDE.md rule 5): everything here answers an edge,
/// an acknowledgement or a naming the node already has.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/storage/encrypted_store.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;
import 'package:mycelium/durable_stock.dart';

/// How an own object leaves the device.
enum OwnWay {
  /// Whole in the cover stream (`0x06`); followed until named by two others.
  fedIn,

  /// Deposited (`0x90`); followed until acknowledged by two holders.
  deposited,
}

/// One own object followed out.
class OwnObject {
  /// "two other nodes" (§16.4 "Reports"), "two acknowledgements" (§16.7).
  static const int kThroughAt = 2;

  final ModerationObject object;
  final OwnWay way;
  final int savedMs;

  /// The other nodes that named it (fed in) or acknowledged it (deposited),
  /// `address:port`.
  final Set<String> nodes;

  OwnObject(this.object, this.way, this.savedMs, Set<String> nodes)
      : nodes = {...nodes};

  bool get through => nodes.length >= kThroughAt;

  String get key => bytesToHex(object.hash);

  Map<String, dynamic> toJson() => {
        'b': base64Encode(object.bytes),
        'w': way.name,
        't': savedMs,
        'n': nodes.toList()..sort(),
      };

  static OwnObject? fromJson(Map<String, dynamic> j) {
    try {
      final o = ModerationObject.parse(base64Decode(j['b'] as String));
      final w = OwnWay.values.firstWhere((v) => v.name == j['w']);
      if (o == null) return null;
      return OwnObject(o, w, (j['t'] as num).toInt(),
          {...((j['n'] as List?) ?? const []).cast<String>()});
    } catch (_) {
      return null; // a damaged row is skipped
    }
  }
}

/// The own objects of the moderation channel this device follows out.
class ModerationDeposits {
  /// Where the rows lie; `null`: memory only.
  final EncryptedStore? db;
  final DateTime Function() _now;
  final CLogger _log;
  final Map<String, OwnObject> _own = {};
  final Set<String> _depositing = {};

  /// Asked for again while a deposit of the same object ran.
  final Set<String> _again = {};

  ModerationDeposits(
      {this.db, DateTime Function()? clock, String? profileDir})
      : _now = clock ?? DateTime.now,
        _log = CLogger.get('moderation', profileDir: profileDir) {
    _load();
  }

  /// The followed objects (a copy).
  List<OwnObject> get all => _own.values.toList();

  OwnObject? operator [](Uint8List hash) => _own[bytesToHex(hash)];

  /// Follows [object] from now on (a second call keeps the first row).
  OwnObject follow(ModerationObject object, OwnWay way) {
    final o = _own.putIfAbsent(bytesToHex(object.hash),
        () => OwnObject(object, way, _now().millisecondsSinceEpoch, {}));
    _persist(o);
    return o;
  }

  /// [node] named the identifier [hash] — counts for a fed-in object.
  /// Whether it is through now (the caller stops feeding it in).
  bool named(Uint8List hash, String node) {
    final o = _own[bytesToHex(hash)];
    if (o == null || o.way != OwnWay.fedIn || o.through) return false;
    if (!o.nodes.add(node)) return false;
    _persist(o);
    if (o.through) {
      _log.info('moderation: own ${ModerationKind.name(o.object.kind)} '
          '${o.key.substring(0, 8)} named by ${o.nodes.length} other nodes');
      _drop(o.key);
    }
    return o.through;
  }

  /// Deposits [o] through [transport] unless it is through; the
  /// acknowledgements come back as events. Already on its way: one more run
  /// follows when that one ends without two acknowledgements. Only a call
  /// from outside (an edge) asks for it, never the end of a run, so a holder
  /// that always refuses starts no loop.
  void deposit(OwnObject o, DurableTransport? transport, int channel) {
    if (o.way != OwnWay.deposited || o.through || transport == null) return;
    if (!_depositing.add(o.key)) {
      _again.add(o.key);
      return;
    }
    var stopped = false;
    // A second acknowledgement of the same holder would not count.
    transport.deposit(channel, o.object.bytes, acknowledged: o.nodes).listen((e) {
      if (e.ended && e.reason == kDepositStopped) stopped = true;
      final h = e.holder;
      if (!e.ended && h != null && o.nodes.add(h)) _persist(o);
    }, onDone: () {
      final again = _again.remove(o.key);
      _depositing.remove(o.key);
      _log.info('moderation: deposit of own '
          '${ModerationKind.name(o.object.kind)} ${o.key.substring(0, 8)} '
          'ended — ${o.nodes.length} acknowledgement(s)');
      if (o.through) {
        _drop(o.key);
      } else if (again && !stopped && _own.containsKey(o.key)) {
        deposit(o, transport, channel);
      }
    });
  }

  /// Forgets the row of [hash] (through, or no longer held here).
  void forget(Uint8List hash) => _drop(bytesToHex(hash));

  void _drop(String key) {
    _again.remove(key);
    if (_own.remove(key) == null) return;
    try {
      db?.removeEntry(DeviceStore.areaModerationOwn, key);
    } catch (err) {
      _log.warn('moderation: remove own row failed: $err');
    }
  }

  void _persist(OwnObject o) {
    if (!_own.containsKey(o.key)) return;
    try {
      db?.putEntry(DeviceStore.areaModerationOwn, o.key, o.toJson());
    } catch (err) {
      _log.warn('moderation: persist own row failed: $err');
    }
  }

  void _load() {
    final db = this.db;
    if (db == null) return;
    try {
      for (final e in db.loadArea(DeviceStore.areaModerationOwn).entries) {
        final o = OwnObject.fromJson(e.value);
        if (o != null) _own[e.key] = o;
      }
    } catch (err) {
      _log.warn('moderation: load own rows failed: $err');
    }
  }
}
