/// The shared stock of one-time prekeys across the own devices of ONE
/// identity (V4.2 §14.3 "Decided: a shared stock", "Capability"; §14.7 Type
/// 15; §4.6 "Within 4.2"; D-155 with its side note of 02.12.2026; S447 U-0,
/// package P9b). The document it places stands in `prekey_shared.dart`, the
/// share in `prekey_share_rank.dart`; the application carries the documents
/// over the own line and keeps this file's entries in its store
/// ([PrekeySharedPort]).
///
/// ── WHAT GOES, AND WHEN ────────────────────────────────────────────────
/// Only while the set holds another device ([PrekeyShared.active]); a single
/// device keeps nothing here and sends no Type 15.
/// - An own batch issued: its stored form, with its secrets, AT ONCE
///   ([PrekeyShared.onDue]); it rides to its peer only once placed
///   ([PrekeyPoolEvents.placed]) — "before the batch leaves".
/// - A peer's capsule taken in for an own batch: the capsule, AT ONCE; kept
///   here before the acknowledgement and placed at the next start where it
///   was not ([PrekeyShared.due] `start`).
/// - At an edge (§8.2): the own keys consumed and the public parts of the
///   peers' batches taken in — one document per edge where there is
///   something, never one per opened envelope.
/// - A change of the set: every batch of peers is discarded and the notice
///   alone goes ([PrekeyShared.setDevices]); after more than 7 days without
///   a collection the notice with `b` ([PrekeyShared.due] `back`), answered
///   with the own batches still unexpired and their capsules
///   ([PrekeyShared.answer]).
///
/// ── WHAT A DOCUMENT DOES HERE ([PrekeyShared.take]) ─────────────────────
/// Consumed keys go at once, with every `ss_n` derived for them and the
/// batch's ML-KEM secret with its last key. An own batch is taken where this
/// device does not hold it, of the current round and unexpired; where it
/// does, a key gone on either side stays gone and the capsules are joined. A
/// capsule is opened with the batch's ML-KEM secret into its `ss_n`. A
/// peer's batch is taken only from a device that names the same set. The
/// sender is entered as having sent a Type 15, naming that set.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_pool.dart';
import 'package:mycelium/prekey_share_rank.dart';
import 'package:mycelium/prekey_shared.dart';
import 'package:mycelium/prekey_stock.dart' show PrekeyShare, PrekeyTakeIn;

/// Where the entries of the shared stock are kept — the application's store
/// (area of its own), or [PrekeySharedMemory].
abstract interface class PrekeySharedPort {
  Map<String, String> entries();
  void put(String key, String value);
  void remove(String key);
}

/// The entries in memory — for the smokes of this package.
class PrekeySharedMemory implements PrekeySharedPort {
  final Map<String, String> kept = {};
  @override
  Map<String, String> entries() => Map.of(kept);
  @override
  void put(String key, String value) => kept[key] = value;
  @override
  void remove(String key) => kept.remove(key);
}

/// What one Type 15 did here.
typedef PrekeyStockTaken = ({
  bool first,
  String set,
  bool back,
  int own,
  int capsules,
  int consumed,
  int peers,
  List<String> newRound
});

const String _kSet = 'set';
const String _kHeard = 'heard:';
const String _kOwn = 'own:';
const String _kCapsule = 'capsule:';
const String _kUsed = 'used:';
const String _kPeer = 'peer:';

final SodiumFFI _na = SodiumFFI();

/// The shared stock of ONE identity, over its [pool] — see the file head.
class PrekeyShared implements PrekeyPoolEvents {
  final PrekeyPool pool;
  final PrekeySharedPort port;
  final Map<String, String> _e;
  final Map<String, String> _built = {};
  String _me = '';
  List<String> _set = const [];

  /// Something is to be placed at once: an own batch was issued or a
  /// capsule taken in. The application calls [due] and places.
  void Function()? onDue;

  PrekeyShared._(this.pool, this.port) : _e = Map.of(port.entries());

  /// Wires the shared stock to [pool] (once; again returns the same).
  static PrekeyShared wire(PrekeyPool pool, PrekeySharedPort port) {
    final s = of(pool) ?? PrekeyShared._(pool, port);
    pool.events = s;
    pool.held.share = s.share;
    return s;
  }

  /// The shared stock wired to [pool], or null.
  static PrekeyShared? of(PrekeyPool pool) {
    final e = pool.events;
    return e is PrekeyShared ? e : null;
  }

  /// Whether the set holds another device.
  bool get active => _set.length > 1;

  /// The name of the set this device holds (`prekey_share_rank.dart`).
  String get setName => prekeySetName(_set);

  /// This device's share of a peer's batch (§14.3).
  PrekeyShare share() => prekeyShareOf(me: _me, set: _set, heard: _heard());

  /// Whether [device] has sent this device a Type 15 (§4.6 "Within 4.2").
  bool sentBy(String device) => _e.containsKey('$_kHeard${device.toLowerCase()}');

  /// Whether every other device of the set has sent a Type 15 — the bit 32
  /// of the identity (§14.3 "Capability").
  bool get everySent => _set.every((d) => d == _me || sentBy(d));

  /// The set this device holds: [me] and [set] (DeviceIDs in hex, [me]
  /// among them). Returns whether it changed against the set kept — then
  /// every batch of peers is gone and the caller sends the notice ([due]
  /// `notice`). A first set of one device is no change.
  bool setDevices(String me, Iterable<String> set) {
    _me = me.toLowerCase();
    _set = prekeySetOf(prekeySetName({...set, me}));
    final name = setName, before = _e[_kSet];
    if (before == name) return false;
    _put(_kSet, name);
    for (final k in _e.keys.where((k) => k.startsWith(_kHeard)).toList()) {
      if (!_set.contains(k.substring(_kHeard.length))) _remove(k);
    }
    if (before == null && !active) return false;
    discardPeers();
    pool.report?.call('prekeys: the device set changed (${_set.length} '
        'device(s)) — the batches of peers discarded, stage 3 until it is '
        'settled (§14.3)');
    return true;
  }

  /// Discards every batch of peers this device holds (§14.3).
  void discardPeers() {
    for (final p in pool.store.pairs()) {
      pool.held.discard(p);
    }
    for (final k in _e.keys.where((k) => k.startsWith(_kPeer)).toList()) {
      _remove(k);
    }
  }

  // ── told by the pool ───────────────────────────────────────────────────

  @override
  void issued(String pair, PrekeyBatchId id) {
    if (!active) return;
    _put('$_kOwn${_id(pair, id)}', '');
    onDue?.call();
  }

  @override
  void consumed(String pair, PrekeyBatchId id, int position) {
    if (!active) return;
    final k = '$_kUsed${_id(pair, id)}';
    _put(k, '${(int.tryParse(_e[k] ?? '') ?? 0) | (1 << position)}');
  }

  @override
  void capsule(String pair, PrekeyBatchId id, Uint8List capsule) {
    if (!active) return;
    _put('$_kCapsule${_hex(_na.sha256(capsule))}',
        jsonEncode({'p': pair, 'r': id.round, 'f': id.first, 'k': base64Encode(capsule)}));
    onDue?.call();
  }

  @override
  void peerTaken(String pair, PrekeyBatchId id) {
    if (active) _put('$_kPeer${_id(pair, id)}', '');
  }

  @override
  bool placed(String pair, PrekeyBatchId id) => !_e.containsKey('$_kOwn${_id(pair, id)}');

  // ── what goes out ──────────────────────────────────────────────────────

  /// The pieces to place now: own batches and capsules not yet placed; at
  /// an [edge] also the consumed keys and the batches of peers. [notice]
  /// and [back]: one document even when there is nothing to carry. Nothing
  /// while this device is alone. After placing, the caller calls [done].
  List<PrekeyStockPiece> due(
      {bool edge = false, bool notice = false, bool back = false, DateTime? now}) {
    if (!active) return const [];
    now ??= DateTime.now();
    final items = <PrekeyStockItem>[];
    for (final e in _e.entries.toList()) {
      final k = e.key;
      PrekeyStockItem? item;
      if (k.startsWith(_kOwn)) {
        final (pair, id) = _parse(k.substring(_kOwn.length));
        final b = _ownBytes(pair, id, now);
        if (b != null) item = _item(k, pair, own: b);
      } else if (k.startsWith(_kCapsule)) {
        final j = jsonDecode(e.value) as Map<String, dynamic>;
        item = _item(k, null, capsule: (
          pair: j['p'] as String,
          batch: (round: j['r'] as int, first: j['f'] as int),
          capsule: base64Decode(j['k'] as String)
        ));
      } else if (!edge) {
        continue;
      } else if (k.startsWith(_kUsed)) {
        final (pair, id) = _parse(k.substring(_kUsed.length));
        item = _item(k, null, consumed: (pair: pair, batch: id, positions: int.parse(e.value)));
      } else if (k.startsWith(_kPeer)) {
        final (pair, id) = _parse(k.substring(_kPeer.length));
        for (final h in pool.held.batches(pair, now: now)) {
          if (h.batch.id == id) item = _item(k, pair, peer: prekeyBatchWrite(h.batch));
        }
      } else {
        continue;
      }
      if (item == null) {
        _remove(k); // gone meanwhile: expired, used up or discarded
        continue;
      }
      _built[k] = e.value;
      items.add(item);
    }
    return prekeyStockPieces(_set, items, notice: notice || back, back: back);
  }

  /// [piece] was placed: its entries go, unless they changed since [due].
  void done(PrekeyStockPiece piece) {
    for (final k in piece.keys) {
      if (k.isNotEmpty && _e[k] == _built.remove(k)) _remove(k);
    }
  }

  /// For the log (S451 OL-1, §14.3): the own batches [piece] places, each
  /// as [prekeyBatchLabel] — empty when it carries none.
  String ownLabels(PrekeyStockPiece piece) => [
        for (final k in piece.keys)
          if (k.startsWith(_kOwn))
            switch (_parse(k.substring(_kOwn.length))) {
              (final pair, final id) => prekeyBatchLabel(pair, id)
            }
      ].join(', ');

  /// The answer to a device back after more than 7 days (§14.3 "Return"):
  /// the own batches still unexpired, with the capsules taken in for them.
  List<PrekeyStockPiece> answer({DateTime? now}) {
    if (!active) return const [];
    now ??= DateTime.now();
    return prekeyStockPieces(_set, [
      for (final p in pool.store.pairs().toList()..sort())
        for (final b in pool.recordOf(p, now)?.own ?? const <Uint8List>[])
          _item('', p, own: b)
    ], notice: true);
  }

  // ── what comes in ──────────────────────────────────────────────────────

  /// A Type 15 from own device [from] — see the file head.
  PrekeyStockTaken take(String from, PrekeyStockDoc doc, {DateTime? now}) {
    now ??= DateTime.now();
    final name = prekeySetName(doc.set);
    final first = !sentBy(from);
    _put('$_kHeard${from.toLowerCase()}', name);
    var consumed = 0, own = 0, caps = 0, peers = 0;
    for (final x in doc.consumed) {
      consumed += pool.stockConsumed(x, now: now);
    }
    for (final e in doc.own.entries) {
      for (final b in e.value) {
        if (pool.stockOwn(e.key, b, now: now)) own++;
      }
    }
    for (final c in doc.capsules) {
      if (pool.stockCapsule(c, now: now)) caps++;
    }
    final newRound = <String>[];
    if (name == setName) {
      for (final e in doc.peers.entries) {
        for (final b in e.value) {
          final PrekeyBatch batch;
          try {
            batch = prekeyBatchRead(b);
          } on FormatException {
            continue;
          }
          final r = pool.held.take(e.key, batch, now: now, fromOwn: true);
          if (r == PrekeyTakeIn.taken || r == PrekeyTakeIn.newRound) peers++;
          if (r == PrekeyTakeIn.newRound) newRound.add(e.key);
        }
      }
    }
    pool.report?.call('prekeys: Type 15 from ${_short(from)} — $consumed key(s) '
        'deleted, $own own batch(es), $caps capsule(s), $peers batch(es) of '
        'peers taken${name == setName ? '' : ' (another set named: peers passed over)'}'
        '${doc.back ? ', back after more than 7 days' : ''} (§14.3)');
    return (
      first: first,
      set: name,
      back: doc.back,
      own: own,
      capsules: caps,
      consumed: consumed,
      peers: peers,
      newRound: newRound
    );
  }

  /// The stored form of own batch [id] of [pair], or null once it is gone.
  Uint8List? _ownBytes(String pair, PrekeyBatchId id, DateTime now) {
    for (final b in pool.recordOf(pair, now)?.own ?? const <Uint8List>[]) {
      final o = PrekeyOwnBatch.fromBytes(b);
      final hit = o != null && o.batch.id == id;
      o?.erase();
      if (hit) return b;
    }
    return null;
  }

  Map<String, String> _heard() => {
        for (final e in _e.entries)
          if (e.key.startsWith(_kHeard)) e.key.substring(_kHeard.length): e.value
      };

  void _put(String k, String v) {
    _e[k] = v;
    port.put(k, v);
  }

  void _remove(String k) {
    _e.remove(k);
    port.remove(k);
  }
}

PrekeyStockItem _item(String key, String? pair,
        {Uint8List? own, PrekeyStockCapsule? capsule, PrekeyStockConsumed? consumed, Uint8List? peer}) =>
    (key: key, pair: pair, own: own, capsule: capsule, consumed: consumed, peer: peer);

String _id(String pair, PrekeyBatchId id) => '$pair:${id.round}:${id.first}';

(String, PrekeyBatchId) _parse(String s) {
  final p = s.split(':');
  return (p[0], (round: int.parse(p[1]), first: int.parse(p[2])));
}

String _hex(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

String _short(String s) => s.length > 8 ? s.substring(0, 8) : s;
