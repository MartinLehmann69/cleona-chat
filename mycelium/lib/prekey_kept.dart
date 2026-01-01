/// The own stock as the receiver tries it, kept in memory (V4.2 §4.6 item 2
/// "Which candidates", "Price, stated in full"; §4.6 "A second copy").
///
/// ── WHY (S457 GC-10) ─────────────────────────────────────────────────────
/// A message or an acknowledgement is opened without a pair; the pool then
/// read the record of EVERY pair from the store for each envelope (query,
/// unpacking, decoding of every own batch) and, if nothing opened, once
/// more for the marks against a second copy. With 17 contacts that grew to
/// 334 ms per envelope. The norm's price is one SHA-256 over 64 B per
/// candidate. Here the candidates and the marks are kept per pair.
///
/// ── WHY PER PAIR (S459 GC-11) ────────────────────────────────────────────
/// Every opening writes the record of its pair (`PrekeyPool.handedOver`:
/// the key goes, the mark is left). Kept "until the next write", the stock
/// was therefore read whole again on every receipt, and the reading grew
/// with the marks of 15 days (26 → 245 ms per envelope at the owner of a
/// group of 17). Now a write replaces only the pair it wrote, from the
/// record as it was written — without reading the store.
///
/// ── WHAT IS KEPT ─────────────────────────────────────────────────────────
/// Public parts only: per candidate its batch (public keys, ML-KEM public
/// key), its index and its public key; per mark its envelope hash, the
/// identifier and the time. No secret: `sk_i`, the batch's ML-KEM secret
/// and the `ss_n` of a capsule are still fetched from the store for the
/// ONE candidate the selector named (`PrekeyPool.secretOf`) and zeroed by
/// the opening, as before. The watcher, too, keeps only the public part of
/// what was written ([PrekeyWritten]), never the record with its secrets.
///
/// ── WHEN WHAT IS READ ────────────────────────────────────────────────────
/// Every write goes through [WatchedPrekeyStore], the store the pool hands
/// every writer (`PrekeyPool.store`). It counts writes per pair and keeps
/// the public part of the last record written per pair. The whole stock is
/// read from the store only on the first use, when the round changes
/// ([WatchedPrekeyStore.roundKeep]), when the UTC day changes (a batch goes
/// on the 15th day after issue), when a write failed halfway, or when a
/// pair appears that was not there at the last reading (it keeps the
/// store's order). Otherwise each pair whose count moved since this
/// reader's own last look is replaced from what was written. Two pools over
/// one watcher each keep their own look; a count is never used up. A mark
/// goes 15 days after its time — not on a day boundary — so a mark is
/// checked against its time when asked.
library;

import 'dart:typed_data';

import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_pool.dart';
import 'package:mycelium/prekey_store.dart';

/// The public part of a record as it was written: every key whose secret
/// was still held, of every own batch (round and day are checked by the
/// reader), and the marks against a second copy. [empty]: the record held
/// nothing — the store keeps no row for it.
typedef PrekeyWritten = ({
  List<PrekeyCandidate> candidates,
  List<PrekeyOpened> marks,
  bool empty,
});

/// The store of a pool with a count of its writes: every [put], [drop] and
/// [roundKeep] counts, also one that throws halfway — what stood in memory
/// is then no longer trusted ([resets]).
class WatchedPrekeyStore implements PrekeyStore {
  WatchedPrekeyStore(this.inner);

  /// The store underneath (the message store's area `prekeys`, or memory).
  final PrekeyStore inner;

  int _writes = 0;
  int _resets = 0;
  final Map<String, int> _pairWrites = {};
  final Map<String, PrekeyWritten?> _written = {};

  /// Writes through this store so far.
  int get writes => _writes;

  /// Writes after which nothing written may be taken over per pair: a
  /// round kept, or a write that threw.
  int get resets => _resets;

  /// Writes per pair so far (read only; never used up by a reader).
  Map<String, int> get pairWrites => _pairWrites;

  /// Whether a record of [pair] was written or dropped since this store
  /// was opened.
  bool wasWritten(String pair) => _written.containsKey(pair);

  /// The public part of the last record written for [pair]; `null` if the
  /// pair was dropped (or nothing was written, see [wasWritten]).
  PrekeyWritten? writtenOf(String pair) => _written[pair];

  @override
  PrekeyRecord? load(String pair) => inner.load(pair);

  @override
  Set<String> pairs() => inner.pairs();

  @override
  int round() => inner.round();

  @override
  void put(String pair, PrekeyRecord record) {
    try {
      inner.put(pair, record);
    } catch (_) {
      _failed(pair);
      rethrow;
    }
    _count(pair, _publicOf(record));
  }

  @override
  void drop(String pair) {
    try {
      inner.drop(pair);
    } catch (_) {
      _failed(pair);
      rethrow;
    }
    _count(pair, null);
  }

  @override
  void roundKeep(int round) {
    try {
      inner.roundKeep(round);
    } finally {
      _writes++;
      _resets++;
    }
  }

  @override
  int takeAfter() => inner.takeAfter();

  /// Not counted: the day concerns batches of peers only, never a candidate
  /// or a mark of the own stock.
  @override
  void takeAfterKeep(int day) => inner.takeAfterKeep(day);

  void _count(String pair, PrekeyWritten? w) {
    _writes++;
    _pairWrites[pair] = (_pairWrites[pair] ?? 0) + 1;
    _written[pair] = w;
  }

  void _failed(String pair) {
    _writes++;
    _resets++;
    _pairWrites[pair] = (_pairWrites[pair] ?? 0) + 1;
    _written.remove(pair);
  }

  static PrekeyWritten _publicOf(PrekeyRecord r) {
    final candidates = <PrekeyCandidate>[];
    for (final b in r.own) {
      final o = PrekeyOwnBatch.fromBytes(b);
      if (o == null) continue; // `recordOf` drops what does not read
      for (var i = 0; i < kPrekeyBatchKeys; i++) {
        if (o.secrets[i] != null) {
          candidates.add((batch: o.batch, index: o.batch.first + i, publicKey: o.batch.keys[i]));
        }
      }
      o.erase();
    }
    return (candidates: candidates, marks: r.opened, empty: r.isEmpty);
  }
}

/// A mark against a second copy and the pair whose record holds it.
typedef PrekeyMarkOf = ({String pair, PrekeyOpened mark});

/// The candidates and marks of [pool], kept per pair (see the header).
class PrekeyKept {
  PrekeyKept(this.pool);

  final PrekeyPool pool;

  /// Per pair in the store's order; a pair with nothing held has an empty
  /// list. Replaced whole on every change: an iterable handed out before
  /// goes on over what it began with.
  Map<String, List<PrekeyCandidate>>? _candidates;
  final Map<String, List<PrekeyOpened>> _marksOf = {};
  final Map<String, List<PrekeyMarkOf>> _byHash = {};
  final Map<Uint8List, String> _pairOfKey = Map.identity();
  Map<String, int> _seen = const {};
  int _writes = -1;
  int _resets = -1;
  int _day = -1;
  int _round = -1;

  /// The candidates of [pair], or of every pair in the store's order —
  /// the same keys, in the same order, as reading every record would give.
  Iterable<PrekeyCandidate> candidates({String? pair, required DateTime now}) {
    final all = _fresh(now);
    if (pair != null) return all[pair] ?? const <PrekeyCandidate>[];
    return all.values.expand((c) => c);
  }

  /// The pair whose batch carries candidate [c], or `null` if [c] was not
  /// handed out here. A key belongs to one pair for good.
  String? pairOf(PrekeyCandidate c) => _pairOfKey[c.publicKey];

  /// The first mark with [envelopeHash] younger than [kPrekeyMarkKeep] at
  /// [now], of [pair] or of any pair.
  PrekeyMarkOf? copyOf(Uint8List envelopeHash,
      {String? pair, required DateTime now}) {
    _fresh(now);
    for (final m in _byHash[_hex(envelopeHash)] ?? const <PrekeyMarkOf>[]) {
      if (pair != null && m.pair != pair) continue;
      if (now.difference(m.mark.at) >= kPrekeyMarkKeep) continue;
      return m;
    }
    return null;
  }

  /// The kept candidates: as they are, followed per pair, or read whole
  /// (see the header, "When what is read").
  Map<String, List<PrekeyCandidate>> _fresh(DateTime now) {
    final store = pool.store;
    final day = prekeyDay(now);
    final kept = _candidates;
    if (kept != null && _resets == store.resets && _day == day) {
      if (_writes == store.writes) return kept;
      if (_follow(kept)) return _candidates!;
    }
    return _readAll(day, now);
  }

  /// Replaces every pair whose count moved since [_seen] from what was
  /// written. `false`: a pair is new here, or its write is not known — the
  /// caller reads the whole stock.
  bool _follow(Map<String, List<PrekeyCandidate>> kept) {
    final store = pool.store;
    final moved = [
      for (final e in store.pairWrites.entries)
        if (_seen[e.key] != e.value) e.key
    ];
    for (final p in moved) {
      if (!store.wasWritten(p)) return false;
      final w = store.writtenOf(p);
      if (!kept.containsKey(p) && w != null && !w.empty) return false;
    }
    final next = Map.of(kept);
    final seen = Map.of(_seen);
    for (final p in moved) {
      _replace(next, p, store.writtenOf(p));
      seen[p] = store.pairWrites[p]!;
    }
    _candidates = Map.unmodifiable(next);
    _seen = seen;
    _writes = store.writes;
    return true;
  }

  /// Puts the public part [w] of [pair] into [next], its keys into
  /// [_pairOfKey] and its marks into [_byHash]. A key or a mark that was
  /// there already keeps its object.
  void _replace(Map<String, List<PrekeyCandidate>> next, String pair, PrekeyWritten? w) {
    final old = next[pair] ?? const <PrekeyCandidate>[];
    final byIndex = {for (final c in old) c.index: c};
    final list = <PrekeyCandidate>[];
    for (final c in w?.candidates ?? const <PrekeyCandidate>[]) {
      // The test of `PrekeyPool.recordOf`: the current round, under 15 days.
      if (c.batch.round != _round || _day - c.batch.day >= kPrekeyKeepDays) continue;
      final o = byIndex[c.index];
      list.add(o != null && _equal(o.publicKey, c.publicKey) ? o : c);
    }
    final stays = Set<Uint8List>.identity()..addAll(list.map((c) => c.publicKey));
    for (final c in old) {
      if (!stays.contains(c.publicKey)) _pairOfKey.remove(c.publicKey);
    }
    for (final c in list) {
      _pairOfKey[c.publicKey] = pair;
    }
    if (w == null || w.empty) {
      next.remove(pair);
    } else {
      next[pair] = List.unmodifiable(list);
    }
    _replaceMarks(pair, w?.marks ?? const <PrekeyOpened>[]);
  }

  /// The marks of [pair] become [marks]. They are only appended at the end
  /// and taken away at the start (15 days), so the old list is found again
  /// as a start of the new one: only what went and what came is touched.
  void _replaceMarks(String pair, List<PrekeyOpened> marks) {
    final old = _marksOf[pair] ?? const <PrekeyOpened>[];
    var gone = 0;
    if (marks.isEmpty) {
      gone = old.length;
    } else {
      while (gone < old.length && !_same(old[gone], marks.first)) {
        gone++;
      }
      final left = old.length - gone;
      var matches = left <= marks.length;
      for (var i = 0; matches && i < left; i++) {
        matches = _same(old[gone + i], marks[i]);
      }
      if (!matches) gone = old.length; // any other change: all anew
    }
    for (final m in old.take(gone)) {
      final key = _hex(m.hash);
      final list = _byHash[key];
      list?.removeWhere((x) => x.pair == pair && identical(x.mark, m));
      if (list != null && list.isEmpty) _byHash.remove(key);
    }
    final stay = old.length - gone;
    final came = marks.skip(stay).toList();
    for (final m in came) {
      (_byHash[_hex(m.hash)] ??= []).add((pair: pair, mark: m));
    }
    final held = [...old.skip(gone), ...came];
    if (held.isEmpty) {
      _marksOf.remove(pair);
    } else {
      _marksOf[pair] = held;
    }
  }

  /// Reads every record from the store (`recordOf` removes what has
  /// expired — the deletion "when the stock is read", §4.6 item 3).
  Map<String, List<PrekeyCandidate>> _readAll(int day, DateTime now) {
    final store = pool.store;
    final candidates = <String, List<PrekeyCandidate>>{};
    _marksOf.clear();
    _byHash.clear();
    _pairOfKey.clear();
    for (final p in store.pairs()) {
      final r = pool.recordOf(p, now);
      if (r == null) continue;
      final list = <PrekeyCandidate>[];
      for (final b in r.own) {
        final o = PrekeyOwnBatch.fromBytes(b)!;
        for (var i = 0; i < kPrekeyBatchKeys; i++) {
          if (o.secrets[i] != null) {
            final c = (batch: o.batch, index: o.batch.first + i, publicKey: o.batch.keys[i]);
            list.add(c);
            _pairOfKey[c.publicKey] = p;
          }
        }
        o.erase();
      }
      candidates[p] = List.unmodifiable(list);
      if (r.opened.isNotEmpty) _marksOf[p] = [...r.opened];
      for (final m in r.opened) {
        (_byHash[_hex(m.hash)] ??= []).add((pair: p, mark: m));
      }
    }
    final out = Map<String, List<PrekeyCandidate>>.unmodifiable(candidates);
    _candidates = out;
    // Taken AFTER the reads: their own expiry writes are in what was built.
    _seen = Map.of(store.pairWrites);
    _writes = store.writes;
    _resets = store.resets;
    _round = store.round();
    _day = day;
    return out;
  }
}

bool _same(PrekeyOpened a, PrekeyOpened b) =>
    a.at == b.at && a.withheld == b.withheld && _equal(a.hash, b.hash);

bool _equal(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

String _hex(Uint8List b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
