/// The transit of a phone in the moderation channel (owner S442 E-24
/// "Q-2 a": "a phone carries others' reports, votes and consumption objects
/// for 24 h as a transit (not in the stock), names and bundles them; then
/// 'not held'"; v4_2 §5.5 rule 2, §16.0).
///
/// A phone holds of these three kinds only its own (E-15 O-11 a). Without a
/// transit every such object it named or carried would be its own, and it
/// could never bundle (§16.5 "Feed-in", `k = 2` third-party objects). So
/// while an object of another author is younger than [kCoverAgeHours] — the
/// age its identifier stated, the very bound under which identifiers ride
/// in the cover stream (§5.5 rule 2) — the phone:
///
///   * fetches it and checks it as a held one (`ModerationStore.offer`),
///   * keeps it OUTSIDE the stock, yet "each within the part of the budget it
///     draws on" (§16.0 "Holders"): it counts in that part (§21.3.1) beside
///     the held objects, is trimmed or refused with them by the rule of the
///     part (§21.1 priority 3) and shows in the budget state (§25.8) — the
///     store decides that (`ModerationStore._fit`),
///   * names it (cover stream and the answer at an edge) and hands it out
///     (`0x93`) like a held one,
///   * carries it whole in the cover stream and counts it as a third-party
///     object for bundling its own (`moderation_cover.dart`, B10) — once
///     that carrier is attached; it is not yet (owner S443 E-2).
///
/// From 24 h on it leaves the transit for the not-held set (E-10 a). No
/// clock: [expire] is evaluated by the store at the next access — a query
/// of the transport, an edge, an offer.
///
/// ── WHERE IT LIES ─────────────────────────────────────────────────────────
///
/// In the encrypted device database (§21.4.1), area
/// [DeviceStore.areaModerationTransit], one row per object, removed when it
/// expires or is held; nothing beside it (§21.4.2). Kept across a restart so
/// that the state root stays the desktop's and a restarted phone does not
/// fetch the same objects again when they are named (rule 5); with its
/// attestations, so that an object carried "as if it held them" (§16.0
/// "Holders") keeps its age ([ModerationTransit.mark]). The age an
/// identifier stated before the object arrived ([named]) lives in memory
/// only: lost by a restart, the object's arrival stands in for it.
library;

import 'dart:convert';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/storage/encrypted_store.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;
import 'package:mycelium/durable_id.dart' show kCoverAgeHours, objectHash;

/// One object in transit.
class ModerationTransitEntry {
  final ModerationObject object;
  final String hashHex;

  /// When the object was new (minutes since 1970, UTC), by the age its
  /// identifier stated; its arrival when it came without one.
  final int originMinutes;

  /// When this phone took it (minutes since 1970, UTC) — what an acceptance
  /// minute is to a held object: its own attestation names it, and its age
  /// for the trimming order counts from it (`ModerationStore._transitDay`).
  final int takenMinutes;

  /// Its attestations and further-fetch state as the row keeps them
  /// ([ModerationTransit.kMarkKeys]); written by `ModerationStore`, which
  /// alone reads them.
  Map<String, dynamic> marks = const {};

  ModerationTransitEntry(
      this.object, this.hashHex, this.originMinutes, this.takenMinutes);

  int ageMinutes(int nowMinutes) => nowMinutes - originMinutes;
}

class ModerationTransit {
  /// The transit length in minutes (§5.5 rule 2: identifiers younger than
  /// 24 hours ride in the cover stream).
  static const int kTransitMinutes = kCoverAgeHours * 60;

  /// Identifiers named but not yet fetched whose stated age is remembered;
  /// when full, a further one is not remembered (its arrival stands in).
  static const int kPendingAtMost = 100000;

  /// The kinds a phone carries in transit: those it holds only its own.
  static bool carries(int kind) =>
      kind == ModerationKind.report ||
      kind == ModerationKind.vote ||
      kind == ModerationKind.consumption;

  /// The origin of an identifier named [ageHours] ago.
  static int originOf(int nowMinutes, int ageHours) =>
      nowMinutes - ageHours * 60;

  static bool young(int originMinutes, int nowMinutes) =>
      nowMinutes - originMinutes < kTransitMinutes;

  final EncryptedStore? _db;
  final CLogger _log;
  final Map<String, ModerationTransitEntry> _entries = {};
  final Map<String, int> _pending = {};

  /// The oldest origin among entries and pending ones — [expire] does
  /// nothing before it is 24 h old.
  int? _oldest;

  ModerationTransit(this._db, this._log);

  bool contains(String hashHex) => _entries.containsKey(hashHex);
  ModerationTransitEntry? operator [](String hashHex) => _entries[hashHex];
  Iterable<String> get keys => _entries.keys;
  Iterable<ModerationTransitEntry> get entries => _entries.values;
  int get length => _entries.length;

  /// An identifier was named with an origin of [originMinutes]; the earliest
  /// stated origin counts, so no namer lengthens the transit.
  void named(String hashHex, int originMinutes) {
    final prior = _pending[hashHex];
    if (prior != null && prior <= originMinutes) return;
    if (prior == null && _pending.length >= kPendingAtMost) return;
    _pending[hashHex] = originMinutes;
    _older(originMinutes);
  }

  /// The origin [named] remembered for [hashHex], removed; `null` if none.
  int? takeNamed(String hashHex) => _pending.remove(hashHex);

  /// `'t'`: the minute this phone took it ([ModerationTransitEntry
  /// .takenMinutes]).
  void add(ModerationObject object, String hashHex, int originMinutes,
      int takenMinutes) {
    final e = _entries[hashHex] =
        ModerationTransitEntry(object, hashHex, originMinutes, takenMinutes);
    _older(originMinutes);
    _write(e);
  }

  /// The keys of a row that carry an entry's marks, the same as of a held
  /// object's row; absent in a row an earlier version wrote.
  static const kMarkKeys = ['w', 'c', 'n', 's'];

  /// The [marks] of [hashHex] changed: written with its row.
  void mark(String hashHex, Map<String, dynamic> marks) {
    final e = _entries[hashHex];
    if (e == null) return;
    e.marks = marks;
    _write(e);
  }

  void _write(ModerationTransitEntry e) {
    try {
      _db?.putEntry(DeviceStore.areaModerationTransit, e.hashHex, {
        'b': base64Encode(e.object.bytes),
        'o': e.originMinutes,
        't': e.takenMinutes,
        ...e.marks,
      });
    } catch (x) {
      _log.warn('moderation: persist transit failed: $x');
    }
  }

  ModerationTransitEntry? remove(String hashHex) {
    final e = _entries.remove(hashHex);
    if (e != null) _forget(hashHex);
    return e;
  }

  /// Takes out every entry and pending origin 24 h old or older and returns
  /// the entries taken out (the store puts them into the not-held set).
  List<ModerationTransitEntry> expire(int nowMinutes) {
    final oldest = _oldest;
    if (oldest == null || young(oldest, nowMinutes)) return const [];
    final out = [
      for (final e in _entries.values)
        if (!young(e.originMinutes, nowMinutes)) e,
    ];
    for (final e in out) {
      _entries.remove(e.hashHex);
      _forget(e.hashHex);
    }
    _pending.removeWhere((_, o) => !young(o, nowMinutes));
    _oldest = null;
    for (final o in [
      for (final e in _entries.values) e.originMinutes,
      ..._pending.values,
    ]) {
      _older(o);
    }
    if (out.isNotEmpty) {
      _log.debug('moderation: ${out.length} object(s) left the transit '
          '(24 h) for the not-held set');
    }
    return out;
  }

  void _older(int originMinutes) {
    final o = _oldest;
    if (o == null || originMinutes < o) _oldest = originMinutes;
  }

  void _forget(String hashHex) {
    try {
      _db?.removeEntry(DeviceStore.areaModerationTransit, hashHex);
    } catch (e) {
      _log.warn('moderation: remove from transit failed: $e');
    }
  }

  /// Loads the transit from the database; the hash is recomputed from the
  /// bytes, and a row of a kind not carried in transit is dropped.
  void load() {
    final db = _db;
    if (db == null) return;
    try {
      for (final e in db.loadArea(DeviceStore.areaModerationTransit).entries) {
        try {
          final bytes = base64Decode(e.value['b'] as String);
          final o = ModerationObject.parse(bytes);
          final origin = (e.value['o'] as num?)?.toInt();
          if (o == null || origin == null || !carries(o.kind)) continue;
          // A row without `'t'` (written before it was kept) takes its
          // origin, the earliest minute it can have been taken.
          final taken = (e.value['t'] as num?)?.toInt() ?? origin;
          final hashHex = bytesToHex(objectHash(bytes));
          _entries[hashHex] = ModerationTransitEntry(o, hashHex, origin, taken)
            ..marks = {
              for (final k in kMarkKeys)
                if (e.value[k] != null) k: e.value[k],
            };
          _older(origin);
        } catch (_) {/* skip a damaged row */}
      }
    } catch (e) {
      _log.warn('moderation: load transit failed: $e');
    }
  }
}
