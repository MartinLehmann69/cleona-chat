/// A batch of one-time prekeys — its type and its wire form, nothing else
/// (V4.2 §4.6 "Construction.", the table of the batch; §4.3 "PQ cadence";
/// §9.2 count bit `0x20`). S447 U-0, package P2.
///
/// ```
/// round                          8  (§13.3.2, big endian)
/// index of the batch's first key 4  (big endian)
/// day of issue (UTC day)         4  (days since 1970, big endian)
/// 16 X25519 public keys          512
/// ML-KEM-768 public key          1184
///                                ----
///                                1712
/// ```
///
/// **B = 16 is part of the wire form** (§4.6 "Cost."): there is no count
/// field, a batch is exactly [kPrekeyBatchLength] bytes, and key `i` of the
/// batch has the index `first + i`. The index names the key between the two
/// sides of a pair only; it never travels in the clear on an envelope —
/// the envelope names its key by the pseudorandom selector (§4.6 item 2),
/// which the receiver recomputes over its [PrekeyCandidates].
///
/// **What a batch identifies itself by:** its round and the index of its
/// first key (§4.6 "The peer takes a batch in by its round and the index of
/// its first key") — [PrekeyBatch.id].
///
/// **Not here:** minting, storing and the stock (P3, P4), sealing and
/// opening (P1, P5), carrying it behind the list (P6). The secret parts of
/// a batch never travel and have no wire form here.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart' show cryptoScalarMultBytes;

/// B — keys per batch (§4.6 "issued in batches of B = 16").
const int kPrekeyBatchKeys = 16;

/// Length of the round field (§4.6 table, §13.3.2: 8 B).
const int kPrekeyRoundLength = 8;

/// Length of the first-index field and of the day field (4 B each).
const int kPrekeyIndexLength = 4;
const int kPrekeyDayLength = 4;

/// The fixed head: round, first index, day of issue.
const int kPrekeyBatchHead =
    kPrekeyRoundLength + kPrekeyIndexLength + kPrekeyDayLength;

/// 8 + 4 + 4 + 16 × 32 + 1184 = 1712 B (§4.6, §9.2).
const int kPrekeyBatchLength = kPrekeyBatchHead +
    kPrekeyBatchKeys * cryptoScalarMultBytes +
    OqsFFI.mlKemPublicKeyLength;

/// The largest key index: the index is 4 B wherever it is written
/// (`"cleona-msg-prekey/key" ‖ n`, §4.3), so the last key of a batch must
/// still fit.
const int kPrekeyIndexMax = 0xFFFFFFFF;

/// ML-KEM modulus q (FIPS 203): every 12-bit coefficient of the public
/// key's encoded vector lies below it (the encapsulation key check,
/// FIPS 203 §7.2).
const int _kMlKemQ = 3329;

/// The bytes of the encoded vector `t` in an ML-KEM-768 public key
/// (k = 3 polynomials × 256 coefficients × 12 bit); the 32 B seed follows.
const int _kMlKemVectorBytes = 3 * 384;

/// How a batch is named: round and index of its first key.
typedef PrekeyBatchId = ({int round, int first});

/// A batch of [pair] for the log: `<pair, 8 hex>…/<round>/<first, hex>` —
/// the same label in "leaves" (`prekey_rider.dart`) and in "Type 15 deposit
/// started" (`prekey_shared_stock.dart`), so the two can be matched (§14.3).
String prekeyBatchLabel(String pair, PrekeyBatchId id) =>
    '${pair.length > 8 ? pair.substring(0, 8) : pair}…/${id.round}/'
    '${id.first.toRadixString(16)}';

/// One key of a batch as a candidate for the selector (§4.6 item 2): its
/// X25519 public part and where it stands.
typedef PrekeyCandidate = ({PrekeyBatch batch, int index, Uint8List publicKey});

/// The public part of a batch of one-time prekeys.
class PrekeyBatch {
  /// The round it was issued under (§4.6, §13.3.2).
  final int round;

  /// Index of the batch's first key; key `i` has index `first + i`.
  final int first;

  /// Day of issue, UTC days since 1970 (§4.6 item 3).
  final int day;

  /// [kPrekeyBatchKeys] X25519 public keys of 32 B each.
  final List<Uint8List> keys;

  /// The batch's ML-KEM-768 public key, 1184 B.
  final Uint8List mlKemPk;

  /// Throws [FormatException] for any field the wire form cannot carry or a
  /// reader would refuse — the writer never builds what [prekeyBatchRead]
  /// rejects.
  PrekeyBatch({
    required this.round,
    required this.first,
    required this.day,
    required List<Uint8List> keys,
    required Uint8List mlKemPk,
  })  : keys = List.unmodifiable([for (final k in keys) Uint8List.fromList(k)]),
        mlKemPk = Uint8List.fromList(mlKemPk) {
    _check(this);
  }

  PrekeyBatchId get id => (round: round, first: first);

  /// The index of key [i] (0 ≤ i < B).
  int indexOf(int i) => first + i;

  /// Every key of the batch as a selector candidate, in index order.
  Iterable<PrekeyCandidate> get candidates sync* {
    for (var i = 0; i < kPrekeyBatchKeys; i++) {
      yield (batch: this, index: first + i, publicKey: keys[i]);
    }
  }
}

/// Where the receiver looks for the key an envelope names (§4.6 item 2,
/// "Which candidates"): the stock implements it (P4), the opening asks it
/// (P5). The identity KEM key is a candidate, too, but not one of a batch;
/// the opening adds it itself.
abstract interface class PrekeyCandidates {
  /// The keys of the own stock to try. [pair] — the identifier of the pair
  /// an envelope arrived under a code for (step 3, §8.1): only that pair's
  /// stock, at most 2 × B keys. `null` — it arrived directly or from a post
  /// box: the stock of every pair of the identity.
  Iterable<PrekeyCandidate> prekeyCandidates({String? pair});
}

/// The wire form of [b], exactly [kPrekeyBatchLength] bytes.
Uint8List prekeyBatchWrite(PrekeyBatch b) {
  final out = Uint8List(kPrekeyBatchLength);
  ByteData.sublistView(out)
    ..setUint64(0, b.round, Endian.big)
    ..setUint32(kPrekeyRoundLength, b.first, Endian.big)
    ..setUint32(kPrekeyRoundLength + kPrekeyIndexLength, b.day, Endian.big);
  var at = kPrekeyBatchHead;
  for (final k in b.keys) {
    out.setRange(at, at += cryptoScalarMultBytes, k);
  }
  out.setRange(at, at + OqsFFI.mlKemPublicKeyLength, b.mlKemPk);
  return out;
}

/// Reads a batch from exactly [kPrekeyBatchLength] bytes. Throws
/// [FormatException] for any other length and for every field
/// [PrekeyBatch] refuses.
PrekeyBatch prekeyBatchRead(Uint8List p) {
  if (p.length != kPrekeyBatchLength) {
    throw FormatException(
        'prekey batch: ${p.length} B, expected $kPrekeyBatchLength');
  }
  final d = ByteData.sublistView(p);
  final round = d.getUint64(0, Endian.big); // negative if the top bit is set
  final first = d.getUint32(kPrekeyRoundLength, Endian.big);
  final day = d.getUint32(kPrekeyRoundLength + kPrekeyIndexLength, Endian.big);
  var at = kPrekeyBatchHead;
  final keys = [
    for (var i = 0; i < kPrekeyBatchKeys; i++)
      Uint8List.sublistView(p, at, at += cryptoScalarMultBytes),
  ];
  return PrekeyBatch(
      round: round,
      first: first,
      day: day,
      keys: keys,
      mlKemPk: Uint8List.sublistView(p, at, at + OqsFFI.mlKemPublicKeyLength));
}

void _check(PrekeyBatch b) {
  if (b.round < 0) throw const FormatException('prekey batch: round out of range');
  if (b.first < 0 || b.first > kPrekeyIndexMax - (kPrekeyBatchKeys - 1)) {
    throw FormatException('prekey batch: first index ${b.first} out of range');
  }
  if (b.day < 0 || b.day > 0xFFFFFFFF) {
    throw FormatException('prekey batch: day ${b.day} out of range');
  }
  if (b.keys.length != kPrekeyBatchKeys) {
    throw FormatException(
        'prekey batch: ${b.keys.length} keys, expected $kPrekeyBatchKeys');
  }
  final seen = <String>{};
  for (var i = 0; i < kPrekeyBatchKeys; i++) {
    final k = b.keys[i];
    if (k.length != cryptoScalarMultBytes) {
      throw FormatException('prekey batch: key $i is ${k.length} B');
    }
    // An all-zero key yields an all-zero shared secret; two equal keys
    // would make one selector name two indices.
    if (k.every((x) => x == 0)) {
      throw FormatException('prekey batch: key $i is zero');
    }
    if (!seen.add(String.fromCharCodes(k))) {
      throw FormatException('prekey batch: key $i repeats an earlier key');
    }
  }
  _mlKemCheck(b.mlKemPk);
}

/// The ML-KEM-768 encapsulation key check (FIPS 203 §7.2): the right length,
/// and every 12-bit coefficient of the encoded vector below q.
void _mlKemCheck(Uint8List pk) {
  if (pk.length != OqsFFI.mlKemPublicKeyLength) {
    throw FormatException('prekey batch: ML-KEM key is ${pk.length} B');
  }
  for (var i = 0; i < _kMlKemVectorBytes; i += 3) {
    final c0 = pk[i] | (pk[i + 1] & 0x0F) << 8;
    final c1 = pk[i + 1] >> 4 | pk[i + 2] << 4;
    if (c0 >= _kMlKemQ || c1 >= _kMlKemQ) {
      throw FormatException(
          'prekey batch: ML-KEM key coefficient at byte $i not below q');
    }
  }
}
