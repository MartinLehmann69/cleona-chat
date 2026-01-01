/// The content of a Type 15 `PREKEY_STOCK` (V4.2 §14.3 "Decided: a shared
/// stock", §14.7 Type 15; D-155 with its side note of 02.12.2026; S447 U-0,
/// package P9b). What it carries and when it goes is decided in
/// `prekey_shared_stock.dart`; this file only lays it out and reads it.
///
/// ── THE DOCUMENT ───────────────────────────────────────────────────────
/// JSON, as the other own-line types (Types 16 and 19) travel; the app puts
/// it as the payload of the twin-sync envelope:
/// ```
/// {"s": ["<DeviceID hex>", …],           the device set the sender holds
///  "r": bits,                             the later formats the sender reads
///  "b": 1,                                back after more than 7 days
///  "o": {"<pair>": ["<own batch, stored form with secrets, base64>", …]},
///  "c": [{"p": "<pair>", "r": round, "f": first index,
///         "k": "<capsule 1,088 B, base64>"}, …],
///  "x": {"<pair>": [[round, first index, positions (bit j)], …]},
///  "e": {"<pair>": [[round, first index, "<hashes of the envelopes, base64>"], …]},
///  "h": {"<pair>": ["<batch of the peer, public part 1,712 B, base64>", …]}}
/// ```
/// Every field but `s` stands only when it is not empty. `o` carries the
/// own batches exactly as the pool keeps them (`prekey_own_batch.dart`):
/// the secrets and the `ss_n` of the capsules taken in for them — the
/// deposit is sealed like every own-line deposit, in the identity form with
/// a fresh ML-KEM capsule (§4.3, §14.3 "Own batches"). `h` carries public
/// parts only: no secret of a peer's batch travels between own devices. `e`
/// names the envelopes the keys in `x` opened (`prekey_shared_opened.dart`)
/// and never stands without `x`.
///
/// ── PIECES ─────────────────────────────────────────────────────────────
/// A document longer than [kPrekeyStockPieceMax] is cut into pieces, each a
/// document of its own that names the set (§14.3 "Return": "in pieces of at
/// most 32 KB"). An own batch with its secrets is ≈ 6.2 KB in base64, so a
/// piece holds about five.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/prekey_kem.dart' show PrekeyKem;
import 'package:cleona/core/crypto/secure_memory.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_pool.dart';
import 'package:mycelium/prekey_shared_opened.dart';
import 'package:mycelium/prekey_shared_port.dart' show kStockReads;
import 'package:mycelium/prekey_store.dart' show PrekeyRecord;
export 'package:mycelium/prekey_shared_opened.dart';

/// A piece of a Type 15 is at most 32 KB (§14.3 "Return").
const int kPrekeyStockPieceMax = 32 * 1024;

/// One Type 15 as it is read or built.
final class PrekeyStockDoc {
  /// The device set the sender holds, DeviceIDs in hex, sorted.
  final List<String> set;

  /// The sender has collected nothing for more than 7 days (§14.3 "Return").
  final bool back;

  /// The later formats the sender reads (`prekey_shared_port.dart`).
  final int reads;

  /// Own batches with their secrets, per pair (stored form).
  final Map<String, List<Uint8List>> own;
  final List<PrekeyStockCapsule> capsules;
  final List<PrekeyStockConsumed> consumed;

  /// The envelopes the [consumed] keys opened.
  final List<PrekeyStockOpened> opened;

  /// Batches of peers, public parts, per pair.
  final Map<String, List<Uint8List>> peers;

  PrekeyStockDoc(
      {required List<String> set,
      this.back = false,
      this.reads = kStockReads,
      Map<String, List<Uint8List>>? own,
      List<PrekeyStockCapsule>? capsules,
      List<PrekeyStockConsumed>? consumed,
      List<PrekeyStockOpened>? opened,
      Map<String, List<Uint8List>>? peers})
      : set = (List.of(set)..sort()),
        own = own ?? {},
        capsules = capsules ?? [],
        consumed = consumed ?? [],
        opened = opened ?? [],
        peers = peers ?? {};

  /// The hashes named for the consumed keys [x] (§14.3 "Consumption"). A
  /// hash without a row in `x` for its batch is not taken (§20.2).
  List<Uint8List> hashesOf(PrekeyStockConsumed x) => [
        for (final o in opened)
          if (o.pair == x.pair && o.batch == x.batch) ...o.hashes
      ];

  /// Nothing but the set (and the flag): the notice alone.
  bool get isNotice =>
      own.isEmpty && capsules.isEmpty && consumed.isEmpty && peers.isEmpty;

  Map<String, Object> toJson() => {
        's': set,
        if (reads != 0) 'r': reads,
        if (back) 'b': 1,
        if (own.isNotEmpty) 'o': _bytesMap(own),
        if (capsules.isNotEmpty)
          'c': [
            for (final c in capsules)
              {
                'p': c.pair,
                'r': c.batch.round,
                'f': c.batch.first,
                'k': base64Encode(c.capsule)
              }
          ],
        if (consumed.isNotEmpty)
          'x': {
            for (final p in {for (final c in consumed) c.pair})
              p: [
                for (final c in consumed)
                  if (c.pair == p) [c.batch.round, c.batch.first, c.positions]
              ]
          },
        if (opened.isNotEmpty) 'e': prekeyOpenedWrite(opened),
        if (peers.isNotEmpty) 'h': _bytesMap(peers),
      };

  Uint8List encode() => Uint8List.fromList(utf8.encode(jsonEncode(toJson())));

  /// The document in [bytes]; throws [FormatException] where it is not one.
  static PrekeyStockDoc decode(List<int> bytes) {
    final Object? j;
    try {
      j = jsonDecode(utf8.decode(bytes));
    } on Object catch (e) {
      throw FormatException('Type 15 does not read: $e');
    }
    if (j is! Map) throw const FormatException('Type 15: not an object');
    final s = j['s'];
    if (s is! List || s.any((d) => d is! String)) {
      throw const FormatException('Type 15: no device set');
    }
    final caps = <PrekeyStockCapsule>[];
    for (final c in _list(j['c'])) {
      if (c is! Map) throw const FormatException('Type 15: capsule');
      caps.add((
        pair: _string(c['p']),
        batch: (round: _int(c['r']), first: _int(c['f'])),
        capsule: _b64(c['k'])
      ));
    }
    final used = <PrekeyStockConsumed>[];
    for (final e in _map(j['x']).entries) {
      for (final x in _list(e.value)) {
        if (x is! List || x.length != 3) {
          throw const FormatException('Type 15: consumed keys');
        }
        used.add((
          pair: e.key,
          batch: (round: _int(x[0]), first: _int(x[1])),
          positions: _int(x[2]) & 0xFFFF
        ));
      }
    }
    return PrekeyStockDoc(
        set: [for (final d in s) d as String],
        back: j['b'] == 1,
        reads: switch (j['r']) { final int r => r, _ => 0 },
        own: _readBytesMap(j['o']),
        capsules: caps,
        consumed: used,
        opened: prekeyOpenedRead(j['e']),
        peers: _readBytesMap(j['h']));
  }
}

/// What a Type 15 does to the own stock of the receiving device (§14.3
/// "Consumption", "Own batches", "Capsules"; `prekey_shared_stock.dart`
/// calls these).
extension PrekeyStockApply on PrekeyPool {
  /// Deletes the consumed keys [x] names, each with every `ss_n` derived for
  /// it, and the batch's ML-KEM secret with its last key, and keeps [hashes]
  /// — the envelopes the other device opened against them — against a second
  /// copy (§4.6 item 3), all in ONE write. Returns how many keys went.
  int stockConsumed(PrekeyStockConsumed x,
      {List<Uint8List> hashes = const [], DateTime? now}) {
    final at = now ?? DateTime.now();
    final seen = <String>{};
    final marks = [
      for (final h in hashes)
        // Not twice, and not beside the mark of an own opening of the same
        // bytes: that one carries the identifier and is acknowledged again.
        if (seen.add(base64Encode(h)) && copyOf(h, pair: x.pair, now: at) == null)
          prekeyMarkOfOwnDevice(h, at)
    ];
    var n = 0;
    ownApply(x.pair, (o) {
      if (o.batch.id != x.batch) return false;
      var any = false;
      for (var j = 0; j < kPrekeyBatchKeys; j++) {
        if (x.positions & (1 << j) != 0 && o.secrets[j] != null) {
          o.delete(j);
          n++;
          any = true;
        }
      }
      return any;
    }, now: at, marks: marks);
    if (marks.isNotEmpty) {
      report?.call('prekeys: ${marks.length} envelope(s) another own device '
          'opened kept against a second copy (§4.6 item 3, §14.3)');
    }
    return n;
  }

  /// Takes the own batch stored in [b] for [pair]: where this device does
  /// not hold it — of the current round, unexpired — as it comes (the
  /// issuing device rides it, §4.6); where it does, a key gone on either
  /// side stays gone and the capsules are joined. Returns whether anything
  /// changed.
  bool stockOwn(String pair, Uint8List b, {DateTime? now}) {
    now ??= DateTime.now();
    final inc = PrekeyOwnBatch.fromBytes(b);
    if (inc == null) return false;
    if (inc.batch.round != store.round() ||
        prekeyDay(now) - inc.batch.day >= kPrekeyKeepDays ||
        inc.unused == 0) {
      inc.erase();
      return false;
    }
    var held = false, changed = false;
    ownApply(pair, (o) {
      if (o.batch.id != inc.batch.id) return false;
      held = true;
      for (var j = 0; j < kPrekeyBatchKeys; j++) {
        if (inc.secrets[j] == null && o.secrets[j] != null) {
          o.delete(j);
          changed = true;
        }
      }
      for (final c in inc.capsules) {
        if (o.capsules.any((x) => _equal(x.hash, c.hash))) continue;
        o.capsules.add(PrekeyCapsuleTaken(Uint8List.fromList(c.hash), [
          for (var j = 0; j < kPrekeyBatchKeys; j++)
            o.secrets[j] == null || c.keySecrets[j] == null
                ? null
                : Uint8List.fromList(c.keySecrets[j]!)
        ]));
        changed = true;
      }
      return changed;
    }, now: now);
    if (!held) {
      inc.confirmed = true; // the issuing device rides it (§4.6)
      final r = recordOf(pair, now);
      store.put(
          pair,
          PrekeyRecord(
              own: [...?r?.own, inc.toBytes()],
              held: r?.held ?? const [],
              opened: r?.opened ?? const []));
      changed = true;
    }
    inc.erase();
    return changed;
  }

  /// Opens capsule [c] with the batch's ML-KEM secret into its `ss_n`, for
  /// the keys still held. Returns whether it was taken.
  bool stockCapsule(PrekeyStockCapsule c, {DateTime? now}) {
    final hash = _na.sha256(c.capsule);
    var added = false;
    ownApply(c.pair, (o) {
      final sk = o.mlKemSk;
      if (o.batch.id != c.batch || sk == null) return false;
      if (o.capsules.any((x) => _equal(x.hash, hash))) return false;
      final Map<int, Uint8List> ss;
      try {
        ss = PrekeyKem.keySecretsFromCapsule(
            capsule: c.capsule, batchMlKemSk: sk, firstIndex: o.batch.first);
      } on Object {
        return false;
      }
      o.capsules.add(PrekeyCapsuleTaken(hash, [
        for (var j = 0; j < kPrekeyBatchKeys; j++)
          o.secrets[j] == null ? null : ss.remove(o.batch.first + j)
      ]));
      SecureMemory.zeroAll(ss.values.toList());
      return added = true;
    }, now: now);
    return added;
  }
}

final SodiumFFI _na = SodiumFFI();

bool _equal(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

/// One entry to carry, for [prekeyStockPieces]: the section it goes to and
/// the key under which the sender keeps it until it is placed.
typedef PrekeyStockItem = ({
  String key,
  String? pair,
  Uint8List? own,
  PrekeyStockCapsule? capsule,
  PrekeyStockConsumed? consumed,
  Uint8List? peer
});

/// A piece to place, and the entries it carries.
typedef PrekeyStockPiece = ({PrekeyStockDoc doc, List<String> keys});

/// [items] packed into documents of at most [kPrekeyStockPieceMax] bytes,
/// each naming [set]; [back] rides on the first. [notice]: one document even
/// when there is nothing to carry. Empty when there is nothing to place.
/// [values]: the entries by their key — a consumed one names its envelopes
/// there ([prekeyUsedHashes]), and they stand in the piece of their keys.
List<PrekeyStockPiece> prekeyStockPieces(List<String> set, List<PrekeyStockItem> items,
    {bool notice = false, bool back = false, Map<String, String> values = const {}}) {
  final out = <PrekeyStockPiece>[];
  PrekeyStockDoc fresh() => PrekeyStockDoc(set: set, back: back && out.isEmpty);
  var doc = fresh();
  var keys = <String>[];
  var size = doc.encode().length;
  for (final i in items) {
    final hashes = i.consumed == null ? const <Uint8List>[] : prekeyUsedHashes(values[i.key]);
    // 44 characters per hash, the pair and the JSON around them.
    final add = _sizeOf(i) +
        (hashes.isEmpty ? 0 : hashes.length * 44 + i.consumed!.pair.length + 96);
    if (keys.isNotEmpty && size + add > kPrekeyStockPieceMax) {
      out.add((doc: doc, keys: keys));
      doc = fresh();
      keys = [];
      size = doc.encode().length;
    }
    if (i.own case final o?) (doc.own[i.pair!] ??= []).add(o);
    if (i.peer case final h?) (doc.peers[i.pair!] ??= []).add(h);
    if (i.capsule case final c?) doc.capsules.add(c);
    if (i.consumed case final x?) {
      doc.consumed.add(x);
      if (hashes.isNotEmpty) doc.opened.add((pair: x.pair, batch: x.batch, hashes: hashes));
    }
    keys.add(i.key);
    size += add;
  }
  if (keys.isNotEmpty || (notice && out.isEmpty)) out.add((doc: doc, keys: keys));
  return out;
}

/// What [i] adds to a document, generously counted: base64 of its bytes,
/// the pair, the JSON around it.
int _sizeOf(PrekeyStockItem i) {
  final raw = (i.own?.length ?? 0) +
      (i.peer?.length ?? 0) +
      (i.capsule?.capsule.length ?? 0);
  return (raw + 2) ~/ 3 * 4 + (i.pair?.length ?? 0) + 96;
}

Map<String, List<String>> _bytesMap(Map<String, List<Uint8List>> m) => {
      for (final e in m.entries) e.key: [for (final b in e.value) base64Encode(b)]
    };

Map<String, List<Uint8List>> _readBytesMap(Object? x) => {
      for (final e in _map(x).entries)
        e.key: [for (final b in _list(e.value)) _b64(b)]
    };

Map<String, Object?> _map(Object? x) {
  if (x == null) return const {};
  if (x is! Map) throw const FormatException('Type 15: section is not an object');
  return {for (final e in x.entries) _string(e.key): e.value};
}

List<Object?> _list(Object? x) {
  if (x == null) return const [];
  if (x is! List) throw const FormatException('Type 15: section is not a list');
  return x;
}

String _string(Object? x) =>
    x is String ? x : throw const FormatException('Type 15: text expected');

int _int(Object? x) =>
    x is int && x >= 0 ? x : throw const FormatException('Type 15: number expected');

Uint8List _b64(Object? x) {
  try {
    return base64Decode(_string(x));
  } on FormatException {
    throw const FormatException('Type 15: base64 expected');
  }
}
