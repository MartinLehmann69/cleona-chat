import 'dart:isolate';
import 'dart:typed_data';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:fixnum/fixnum.dart';
import 'package:cleona/generated/proto/transport.pb.dart' as proto;

// ---------------------------------------------------------------------------
// ProofOfWork
// ---------------------------------------------------------------------------
//
// The native loop `libcleona_pow` is gone (v4_2 §27-O-7, owner S461 E-12):
// the proofs of work of §8.2 and §15.5.1 run in Dart
// (`mycelium/lib/post_box_proof_of_work.dart`, `admission_pow.dart`), and no
// protocol path called [ProofOfWork.compute].

/// Proof of Work: SHA-256 hashcash-style with leading zero bits.
///
/// compute() finds a nonce such that SHA-256(digest || nonce_8LE) has at least
/// [difficulty] leading zero bits, where digest = SHA-256(data). Pre-hashing
/// makes iteration time O(1) in payload size — critical for large payloads
/// (131KB image: 66s full-data vs <0.1s pre-hashed on ARM64).
class ProofOfWork {
  static const int defaultDifficulty = 20;

  /// Minimum difficulty accepted during verification (transition period).
  static const int minAcceptedDifficulty = 16;

  /// Compute PoW for [data]. Returns proto with nonce, difficulty, hash.
  /// Dart loop with per-iteration SHA-256 FFI calls.
  static proto.ProofOfWork compute(Uint8List data, {int difficulty = defaultDifficulty}) {
    final sodium = SodiumFFI();
    final dataDigest = sodium.sha256(data);
    return _computeDart(sodium, dataDigest, difficulty);
  }

  static proto.ProofOfWork _computeDart(
    SodiumFFI sodium,
    Uint8List dataDigest,
    int difficulty,
  ) {
    final buffer = Uint8List(32 + 8);
    buffer.setRange(0, 32, dataDigest);
    final nonceView = ByteData.sublistView(buffer, 32);

    for (int nonce = 0; ; nonce++) {
      nonceView.setUint64(0, nonce, Endian.little);
      final hash = sodium.sha256(buffer);
      if (_hasLeadingZeroBits(hash, difficulty)) {
        return proto.ProofOfWork()
          ..nonce = Int64(nonce)
          ..difficulty = difficulty
          ..hash = hash;
      }
    }
  }

  /// Compute PoW in a separate isolate to avoid blocking the UI.
  /// Falls back to synchronous computation if isolate fails (e.g. FFI loading on Android).
  static Future<proto.ProofOfWork> computeAsync(Uint8List data, {int difficulty = defaultDifficulty}) async {
    try {
      final result = await Isolate.run(() {
        SodiumFFI(); // Init FFI in isolate
        final pow = ProofOfWork.compute(data, difficulty: difficulty);
        return (pow.nonce.toInt(), pow.difficulty, Uint8List.fromList(pow.hash));
      });
      return proto.ProofOfWork()
        ..nonce = Int64(result.$1)
        ..difficulty = result.$2
        ..hash = result.$3;
    } catch (_) {
      return compute(data, difficulty: difficulty);
    }
  }

  /// Verify PoW: recompute hash and check leading zero bits.
  ///
  /// **ONLY THE PRE-HASHED FORMAT ANY MORE** — `SHA-256(SHA-256(data) ‖ nonce)`.
  ///
  /// ── THE SECOND BRANCH IS GONE (S368) ─────────────────────────────────
  ///
  /// Below it stood a fallback to `SHA-256(data ‖ nonce)`, with the
  /// reasoning "backward compatibility with cached S&F messages".
  /// Store-and-forward is the V3 layer; on the V4.1 line it does not
  /// exist — `storeAndForward` has zero occurrences there. So there is
  /// also no cached message in the old format that the branch could
  /// still hit. Under the owner invariant ("V4.1 is not backward
  /// compatible") it is dead.
  ///
  /// It was moreover MORE EXPENSIVE than the living branch and was run on
  /// EVERY failed forward attempt: it hashes the COMPLETE payload, whereas
  /// the reason for pre-hashing was precisely to no longer do that
  /// (section 6 of `test/smoke/smoke_pow_prehash.dart` measures exactly
  /// this difference, 1 KB versus 131 KB). A sender who sent 131 KB with
  /// an arbitrary wrong proof thereby bought a second, full hashing round
  /// on the receiving side — a fallback that only made work.
  ///
  /// **Measured what hangs on it:** `ProofOfWork.verify` has ZERO callers
  /// in `lib/` and `bin/` (05.09.2026); the only user is
  /// `smoke_pow_prehash.dart`. That is explicitly named here and not
  /// silently taken along: the function stays, because a missing proof
  /// checker would be a different decision than a removed legacy-format
  /// branch.
  static bool verify(Uint8List data, proto.ProofOfWork pow) {
    if (pow.difficulty < minAcceptedDifficulty) return false;
    final sodium = SodiumFFI();
    final nonce = pow.nonce.toInt();

    final dataDigest = sodium.sha256(data);
    final preHashBuf = Uint8List(32 + 8);
    preHashBuf.setRange(0, 32, dataDigest);
    ByteData.sublistView(preHashBuf, 32).setUint64(0, nonce, Endian.little);
    final preHashResult = sodium.sha256(preHashBuf);
    return _hasLeadingZeroBits(preHashResult, pow.difficulty) &&
        _bytesEqual(preHashResult, pow.hash);
  }

  static bool _bytesEqual(Uint8List a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Check if [hash] has at least [bits] leading zero bits.
  /// Public: shared with AdmissionPow (D3, §13.1.2).
  static bool hasLeadingZeroBits(Uint8List hash, int bits) =>
      _hasLeadingZeroBits(hash, bits);

  static bool _hasLeadingZeroBits(Uint8List hash, int bits) {
    int remaining = bits;
    for (final byte in hash) {
      if (remaining <= 0) return true;
      if (remaining >= 8) {
        if (byte != 0) return false;
        remaining -= 8;
      } else {
        // Check top [remaining] bits of this byte
        final mask = 0xFF << (8 - remaining);
        if (byte & mask != 0) return false;
        return true;
      }
    }
    return remaining <= 0;
  }
}
