/// The batches held of a peer — the sending side of the one-time prekeys
/// (V4.2 §4.6 items 1 and 3, "confirmed", "Within 4.2"; §4.3 "PQ cadence",
/// "The capsule rides along until it is acknowledged"; §14.3 shared
/// stock). Kept in the pair's record next to the own stock
/// (`prekey_pool.dart`). S447 U-0, package P4.
///
/// ── TAKING A BATCH IN ([PrekeyStock.take]) ─────────────────────────────
/// By its round and the index of its first key. A batch it holds changes
/// nothing; one it held before (round and first index, kept 7 days) is not
/// taken, nor one whose day of issue is earlier than that of the newest it
/// holds — a late copy never displaces a newer batch (§4.6 "confirmed",
/// F-3 a). A batch older than 7 days is not taken; a third pushes out the
/// oldest. A batch of a higher round discards those of lower rounds; the
/// caller seals again what is open (§9.3, P8). Not taken either: one issued
/// up to the day of `prekey_take_after.dart` (§14.3) — a higher round it
/// names still discards the lower ones, whose keys the peer has deleted.
///
/// ── SEALING ([PrekeyStock.sealKey]) — P-1 ──────────────────────────────
/// Only while the batch is less than 7 days old. The capsule is formed once
/// per batch and sending device (§14.3) and STORED with its `ss_n` before
/// the first envelope that carries it leaves; `ss_n` is handed out once and
/// removed from the store in the same write, and the sealing erases it
/// (`PrekeyKem.sealToPrekey`): a sender keeps nothing that opens an
/// envelope it sent (§4.3). The capsule rides along until
/// [PrekeyStock.capsuleAcknowledged].
///
/// ── THE SHARE ([PrekeyStock.share], for P9b) ───────────────────────────
/// With `N` devices of the set ordered by DeviceID, the device of rank `r`
/// seals only against the positions `j` with `j mod N = r`, and only while
/// the set is settled (§14.3). One device: `N = 1`, always settled.
///
/// ── THE STORED FORM ([PrekeyRecord.held]) ──────────────────────────────
/// ```
/// held:  1 = kind | batch 1712 | state 1 (1 capsule formed, 2 acknowledged)
///        | open positions 2 (bit j) | capsule 1088 | 16 × ss_n 512
/// held before:  2 = kind | round 8 | first index 4 | day of issue 4
/// ```
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/prekey_kem.dart' show PrekeyKem;
import 'package:cleona/core/crypto/secure_memory.dart';
import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_pool.dart';
import 'package:mycelium/prekey_store.dart' show PrekeyRecord;

/// Which positions of a peer's batch this device seals against (§14.3).
typedef PrekeyShare = ({int rank, int devices, bool settled});

/// One device: every position, always settled.
const PrekeyShare kPrekeyShareAlone = (rank: 0, devices: 1, settled: true);

/// A key handed out for ONE sealing: `ss_n` in [keySecret] (the sealing
/// erases it), the batch's capsule while it is not acknowledged.
typedef PrekeySealKey = ({
  PrekeyBatchId batch,
  int index,
  Uint8List publicKey,
  Uint8List keySecret,
  Uint8List? capsule
});

/// What became of a batch offered to [PrekeyStock.take].
enum PrekeyTakeIn {
  taken,
  /// Taken, and the held batches of lower rounds discarded (§4.6, §9.3).
  newRound,
  alreadyHeld,
  heldBefore,
  olderThanNewest,
  lowerRound,
  tooOld,
  future,
  /// Issued before the set was settled or the own round raised (§4.6).
  beforeChange,
  /// The same, of a higher round: the held batches of lower rounds are gone.
  beforeChangeNewRound;

  /// What is open to the peer is sealed again (§9.3).
  bool get roundChanged => this == newRound || this == beforeChangeNewRound;
}

/// What the stock shows of a held batch.
typedef PrekeyHeldView = ({PrekeyBatch batch, bool capsuleAcknowledged, int open});

const int _kHeld = 1, _kBefore = 2;
const int _hBatch = 1;
const int _hState = _hBatch + kPrekeyBatchLength;
const int _hMask = _hState + 1;
const int _hCapsule = _hMask + 2;
const int _hSecrets = _hCapsule + OqsFFI.mlKemCiphertextLength;
const int _hLength = _hSecrets + kPrekeyBatchKeys * 32;
const int _bLength = 1 + 8 + 4 + 4;

class _Held {
  final PrekeyBatch batch;
  bool formed, acknowledged;
  int mask;
  Uint8List? capsule;
  final List<Uint8List?> ss;
  _Held(this.batch, {this.formed = false, this.acknowledged = false, this.mask = 0,
      this.capsule, List<Uint8List?>? ss})
      : ss = ss ?? List.filled(kPrekeyBatchKeys, null);

  bool get usedUp => formed && mask == 0;

  void erase() {
    for (final s in ss) {
      if (s != null) SecureMemory.zero(s);
    }
  }

  Uint8List toBytes() {
    final out = Uint8List(_hLength)
      ..[0] = _kHeld
      ..setRange(_hBatch, _hState, prekeyBatchWrite(batch))
      ..[_hState] = (formed ? 1 : 0) | (acknowledged ? 2 : 0);
    ByteData.sublistView(out).setUint16(_hMask, mask, Endian.big);
    if (capsule case final c? when !acknowledged) out.setRange(_hCapsule, _hSecrets, c);
    for (var j = 0; j < kPrekeyBatchKeys; j++) {
      if (ss[j] case final s?) out.setRange(_hSecrets + j * 32, _hSecrets + (j + 1) * 32, s);
    }
    return out;
  }

  static _Held? fromBytes(Uint8List b) {
    if (b.length != _hLength || b[0] != _kHeld) return null;
    try {
      final mask = ByteData.sublistView(b).getUint16(_hMask, Endian.big);
      final formed = b[_hState] & 1 != 0, acknowledged = b[_hState] & 2 != 0;
      return _Held(prekeyBatchRead(Uint8List.sublistView(b, _hBatch, _hState)),
          formed: formed,
          acknowledged: acknowledged,
          mask: mask,
          capsule: formed && !acknowledged
              ? Uint8List.fromList(b.sublist(_hCapsule, _hSecrets))
              : null,
          ss: [
            for (var j = 0; j < kPrekeyBatchKeys; j++)
              mask & (1 << j) == 0
                  ? null
                  : Uint8List.fromList(
                      b.sublist(_hSecrets + j * 32, _hSecrets + (j + 1) * 32))
          ]);
    } on FormatException {
      return null;
    }
  }
}

/// The id and day of a batch held before, from its stored form, or null.
({PrekeyBatchId id, int day})? _before(Uint8List b) {
  if (b.length != _bLength || b[0] != _kBefore) return null;
  final d = ByteData.sublistView(b);
  return (
    id: (round: d.getUint64(1, Endian.big), first: d.getUint32(9, Endian.big)),
    day: d.getUint32(13, Endian.big)
  );
}

Uint8List _beforeOf(PrekeyBatch b) {
  final out = Uint8List(_bLength)..[0] = _kBefore;
  ByteData.sublistView(out)
    ..setUint64(1, b.round, Endian.big)
    ..setUint32(9, b.first, Endian.big)
    ..setUint32(13, b.day, Endian.big);
  return out;
}

/// The batches this side holds of its peers — over the [pool]'s records.
class PrekeyStock {
  final PrekeyPool pool;

  /// The positions this device seals against (§14.3); P9b sets it.
  PrekeyShare Function() share = () => kPrekeyShareAlone;

  /// A higher round of [pair] is about to be kept: called BEFORE the record (§9.3).
  void Function(String pair)? roundGoes;

  PrekeyStock(this.pool);

  /// The held entries of [held] as they stand on [today], or `null` if
  /// nothing changed: a batch 7 days old goes, a batch used up becomes a
  /// mark "held before", which goes 7 days after the batch's issue.
  static List<Uint8List>? prune(List<Uint8List> held, int today) {
    var changed = false;
    final out = <Uint8List>[];
    for (final b in held) {
      final before = _before(b);
      if (before != null) {
        if (today - before.day < kPrekeyUseDays) {
          out.add(b);
        } else {
          changed = true;
        }
        continue;
      }
      final h = _Held.fromBytes(b);
      changed |= h == null || h.usedUp || today - h.batch.day >= kPrekeyUseDays;
      if (h != null && today - h.batch.day < kPrekeyUseDays) {
        out.add(h.usedUp ? _beforeOf(h.batch) : b);
      }
      h?.erase();
    }
    return changed ? out : null;
  }

  /// Takes [b], a batch of [pair], in — see the file head. [fromOwn]: passed
  /// on by an own device (§14.3), not told back; [roundOnly]: only its round counts.
  PrekeyTakeIn take(String pair, PrekeyBatch b, {DateTime? now, bool fromOwn = false, bool roundOnly = false}) {
    now ??= DateTime.now();
    final today = prekeyDay(now);
    if (today - b.day >= kPrekeyUseDays) return PrekeyTakeIn.tooOld;
    if (b.day > today + 1) return PrekeyTakeIn.future;
    final r = pool.recordOf(pair, now);
    final held = _held(r);
    final before = [
      for (final x in r?.held ?? const <Uint8List>[])
        if (_before(x) case final v?) v
    ];
    if (held.any((h) => h.batch.id == b.id)) return _done(held, PrekeyTakeIn.alreadyHeld);
    if (before.any((x) => x.id == b.id)) return _done(held, PrekeyTakeIn.heldBefore);
    final rounds = [...held.map((h) => h.batch.round), ...before.map((x) => x.id.round)];
    final top = rounds.isEmpty ? b.round : rounds.reduce((x, y) => x > y ? x : y);
    if (b.round < top) return _done(held, PrekeyTakeIn.lowerRound);
    final newRound = b.round > top, refused = roundOnly || b.day <= pool.store.takeAfter();
    if (refused && !newRound) return _done(held, PrekeyTakeIn.beforeChange);
    var keep = <Uint8List>[];
    if (newRound) {
      _done(held, null);
      held.clear(); // the lower rounds go, marks included
    } else {
      if (held.any((h) => h.batch.day > b.day)) {
        return _done(held, PrekeyTakeIn.olderThanNewest);
      }
      held.sort((x, y) => x.batch.day.compareTo(y.batch.day));
      while (held.length >= kPrekeyOutstandingMax) {
        final out = held.removeAt(0)..erase();
        keep.add(_beforeOf(out.batch));
      }
      keep = [
        ...(r?.held ?? const <Uint8List>[]).where((x) => _before(x) != null),
        ...keep
      ];
    }
    final entries = [
      ...keep, for (final h in held) h.toBytes(), refused ? _beforeOf(b) : _Held(b).toBytes()]; // refused: the round stays known
    for (final h in held) {
      h.erase();
    }
    // Before the record: after a crash in between, the copy that comes again
    // still finds the lower round, or is taken anew — and is told then.
    if (newRound) roundGoes?.call(pair);
    if (!fromOwn) refused ? pool.events?.peerRefused(pair, b) : pool.events?.peerTaken(pair, b.id);
    pool.store.put(pair, PrekeyRecord(own: r?.own ?? const [], held: entries, opened: r?.opened ?? const []));
    if (refused) return PrekeyTakeIn.beforeChangeNewRound;
    pool.report?.call('prekeys: batch of ${_short(pair)}… taken '
        '(round ${b.round}, day ${b.day}${newRound ? ', new round' : ''})');
    return newRound ? PrekeyTakeIn.newRound : PrekeyTakeIn.taken;
  }

  /// A key of a batch of [pair] to seal ONE envelope against, or `null`
  /// (stage 3, §4.6): no batch less than 7 days old with a position of this
  /// device's share left, or the set is not settled. The oldest batch goes
  /// first. What is handed out is gone from the store when this returns.
  PrekeySealKey? sealKey(String pair, {DateTime? now}) {
    now ??= DateTime.now();
    final s = share();
    if (!s.settled || s.devices < 1 || s.rank < 0 || s.rank >= s.devices) return null;
    var mine = 0;
    for (var j = s.rank; j < kPrekeyBatchKeys; j += s.devices) {
      mine |= 1 << j;
    }
    final today = prekeyDay(now);
    final r = pool.recordOf(pair, now);
    final held = _held(r)..sort((x, y) => x.batch.day.compareTo(y.batch.day));
    _Held? h;
    for (final x in held) {
      if (today - x.batch.day < kPrekeyUseDays && (!x.formed || x.mask != 0)) {
        h = x;
        break;
      }
    }
    if (h == null) return _done(held, null);
    if (!h.formed) {
      final c = PrekeyKem.formCapsule(
          batchMlKemPk: h.batch.mlKemPk, firstIndex: h.batch.first);
      h
        ..formed = true
        ..capsule = c.capsule
        ..mask = mine;
      for (var j = 0; j < kPrekeyBatchKeys; j++) {
        if (mine & (1 << j) != 0) h.ss[j] = c.take(h.batch.first + j);
      }
      c.erase();
    }
    final j = _lowest(h.mask);
    final ks = h.ss[j]!;
    h.ss[j] = null;
    h.mask &= ~(1 << j);
    _write(pair, r!, held);
    final out = (
      batch: h.batch.id,
      index: h.batch.first + j,
      publicKey: h.batch.keys[j],
      keySecret: ks,
      capsule: h.acknowledged ? null : Uint8List.fromList(h.capsule!)
    );
    _done(held, null);
    return out;
  }

  /// The acknowledgement of an envelope that carried the capsule of batch
  /// [id] arrived (§4.3): from now on envelopes against it carry none.
  void capsuleAcknowledged(String pair, PrekeyBatchId id, {DateTime? now}) {
    final r = pool.recordOf(pair, now ?? DateTime.now());
    final held = _held(r);
    final h = held.where((x) => x.batch.id == id && x.formed && !x.acknowledged);
    if (h.isEmpty) return _done(held, null);
    h.first
      ..acknowledged = true
      ..capsule = null;
    _write(pair, r!, held);
    _done(held, null);
  }

  /// Discards every batch held of [pair] (§4.6 "Within 4.2": a notice
  /// without the bit; §13.5.1 restore request; §14.3 set change). Each
  /// stays a mark "held before", so a late copy is not taken again.
  void discard(String pair, {DateTime? now}) {
    final r = pool.recordOf(pair, now ?? DateTime.now());
    final held = _held(r);
    if (held.isEmpty) return;
    pool.store.put(
        pair,
        PrekeyRecord(
            own: r!.own,
            held: [
              ...r.held.where((x) => _before(x) != null),
              for (final h in held) _beforeOf(h.batch)
            ],
            opened: r.opened));
    _done(held, null);
    pool.report?.call('prekeys: ${held.length} batches of ${_short(pair)}… discarded');
  }

  /// The batches held of [pair], without secrets.
  List<PrekeyHeldView> batches(String pair, {DateTime? now}) {
    final held = _held(pool.recordOf(pair, now ?? DateTime.now()));
    final out = [
      for (final h in held)
        (
          batch: h.batch,
          capsuleAcknowledged: h.acknowledged,
          open: h.formed ? _bits(h.mask) : kPrekeyBatchKeys
        )
    ];
    _done(held, null);
    return out;
  }

  void _write(String pair, PrekeyRecord r, List<_Held> held) => pool.store.put(
      pair,
      PrekeyRecord(own: r.own, held: [
        ...r.held.where((x) => _before(x) != null),
        for (final h in held) h.usedUp ? _beforeOf(h.batch) : h.toBytes()
      ], opened: r.opened));

  static List<_Held> _held(PrekeyRecord? r) => [
        for (final b in r?.held ?? const <Uint8List>[])
          if (_Held.fromBytes(b) case final h?) h
      ];

  static T _done<T>(List<_Held> held, T result) {
    for (final h in held) {
      h.erase();
    }
    return result;
  }
}

int _lowest(int mask) {
  var j = 0;
  while (mask & (1 << j) == 0) {
    j++;
  }
  return j;
}

int _bits(int mask) {
  var n = 0;
  for (; mask != 0; mask &= mask - 1) {
    n++;
  }
  return n;
}

String _short(String pair) => pair.length > 8 ? pair.substring(0, 8) : pair;
