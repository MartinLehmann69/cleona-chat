/// One own batch of one-time prekeys with its secrets, and its stored form
/// in [PrekeyRecord.own] (V4.2 §4.6 "Construction.", item 3, "Cost."; §4.3
/// "PQ cadence"; §4.5.3 area `prekeys`). The pool that issues, consumes and
/// deletes these stands in `prekey_pool.dart`; this file only lays them
/// out — a separate file for the line budget. S447 U-0, package P4.
///
/// ```
/// batch (prekey_batch.dart)            1712
/// state: 1 confirmed                      1
/// mask of the keys still held (bit i)     2  big endian
/// ML-KEM-768 secret (zero once gone)   2400
/// 16 × X25519 secret (zero once gone)   512
/// count of capsules taken in              1
/// per capsule: SHA-256(capsule) ‖ 16 × ss_n (zero once gone)   32 + 512
/// ```
/// Local only — it never travels; the store keeps it in the encrypted
/// message store (§4.5.3): 4,628 B per batch and 544 B per capsule taken in.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/secure_memory.dart';
import 'package:mycelium/prekey_batch.dart';
import 'package:mycelium/prekey_store.dart' show PrekeyRecord;

const int _x = 32; // X25519 key and ss_n
const int _oState = kPrekeyBatchLength;
const int _oMask = _oState + 1;
const int _oKemSk = _oMask + 2;
const int _oSecrets = _oKemSk + OqsFFI.mlKemSecretKeyLength;
const int _oCount = _oSecrets + kPrekeyBatchKeys * _x;
const int _oCapsules = _oCount + 1;
const int _capsuleLength = 32 + kPrekeyBatchKeys * _x;

/// A capsule taken in for an own batch: its hash and one `ss_n` per key
/// still held (null once gone).
final class PrekeyCapsuleTaken {
  final Uint8List hash;
  final List<Uint8List?> keySecrets;
  PrekeyCapsuleTaken(this.hash, this.keySecrets);
}

/// One own batch with its secrets, decoded from its stored form.
final class PrekeyOwnBatch {
  final PrekeyBatch batch;
  bool confirmed;
  Uint8List? mlKemSk;
  final List<Uint8List?> secrets;
  final List<PrekeyCapsuleTaken> capsules;

  PrekeyOwnBatch(this.batch,
      {required this.mlKemSk,
      required this.secrets,
      this.confirmed = false,
      List<PrekeyCapsuleTaken>? capsules})
      : capsules = capsules ?? [];

  /// Keys not yet consumed.
  int get unused => secrets.where((s) => s != null).length;

  /// Deletes key [position] and every `ss_n` derived for it; the ML-KEM
  /// secret goes with the last key (§4.6 "FS effect").
  void delete(int position) {
    _zero(secrets[position]);
    secrets[position] = null;
    for (final c in capsules) {
      _zero(c.keySecrets[position]);
      c.keySecrets[position] = null;
    }
    if (unused == 0) {
      _zero(mlKemSk);
      mlKemSk = null;
    }
  }

  /// Zeroes every secret this copy holds.
  void erase() {
    for (var i = 0; i < kPrekeyBatchKeys; i++) {
      _zero(secrets[i]);
      for (final c in capsules) {
        _zero(c.keySecrets[i]);
      }
    }
    _zero(mlKemSk);
  }

  Uint8List toBytes() {
    final out = Uint8List(_oCapsules + capsules.length * _capsuleLength)
      ..setRange(0, kPrekeyBatchLength, prekeyBatchWrite(batch));
    var mask = 0;
    for (var i = 0; i < kPrekeyBatchKeys; i++) {
      final s = secrets[i];
      if (s == null) continue;
      mask |= 1 << i;
      out.setRange(_oSecrets + i * _x, _oSecrets + (i + 1) * _x, s);
    }
    out[_oState] = confirmed ? 1 : 0;
    ByteData.sublistView(out).setUint16(_oMask, mask, Endian.big);
    if (mlKemSk case final k?) out.setRange(_oKemSk, _oSecrets, k);
    out[_oCount] = capsules.length;
    for (var c = 0; c < capsules.length; c++) {
      final at = _oCapsules + c * _capsuleLength;
      out.setRange(at, at + 32, capsules[c].hash);
      for (var i = 0; i < kPrekeyBatchKeys; i++) {
        final s = capsules[c].keySecrets[i];
        if (s != null) out.setRange(at + 32 + i * _x, at + 32 + (i + 1) * _x, s);
      }
    }
    return out;
  }

  /// The batch stored in [b], or `null` if it does not read.
  static PrekeyOwnBatch? fromBytes(Uint8List b) {
    if (b.length < _oCapsules ||
        b.length != _oCapsules + b[_oCount] * _capsuleLength) {
      return null;
    }
    try {
      final mask = ByteData.sublistView(b).getUint16(_oMask, Endian.big);
      Uint8List at(int from, int n) => Uint8List.fromList(b.sublist(from, from + n));
      return PrekeyOwnBatch(
        prekeyBatchRead(Uint8List.sublistView(b, 0, kPrekeyBatchLength)),
        confirmed: b[_oState] & 1 != 0,
        mlKemSk: mask == 0 ? null : at(_oKemSk, OqsFFI.mlKemSecretKeyLength),
        secrets: [
          for (var i = 0; i < kPrekeyBatchKeys; i++)
            mask & (1 << i) == 0 ? null : at(_oSecrets + i * _x, _x)
        ],
        capsules: [
          for (var c = 0; c < b[_oCount]; c++)
            PrekeyCapsuleTaken(at(_oCapsules + c * _capsuleLength, 32), [
              for (var i = 0; i < kPrekeyBatchKeys; i++)
                mask & (1 << i) == 0
                    ? null
                    : at(_oCapsules + c * _capsuleLength + 32 + i * _x, _x)
            ])
        ],
      );
    } on FormatException {
      return null;
    }
  }
}

void _zero(Uint8List? b) {
  if (b != null) SecureMemory.zero(b);
}
