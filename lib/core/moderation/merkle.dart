/// The Merkle tree over the candidate registrations of one language and one
/// selection period (v4_2 §16.4 "Verifiability of the selection"; owner
/// S442 E-8 N-12 a: "Merkle-Baum je Sprache über die Registrierungen").
/// Moderation block B5, S443.
///
/// The tree is the Merkle Tree Hash of RFC 6962 §2.1 (Certificate
/// Transparency), unchanged — an established construction, not a new one:
///
/// ```
/// MTH({})        = SHA-256()
/// MTH({d0})      = SHA-256(0x00 ‖ d0)
/// MTH(D[n])      = SHA-256(0x01 ‖ MTH(D[0:k]) ‖ MTH(D[k:n]))
///                  k = the largest power of two smaller than n
/// ```
///
/// The leaf and node prefixes 0x00 / 0x01 separate the two levels, so no
/// inner node can be passed off as a leaf (second-preimage). The inclusion
/// proof is the audit path of RFC 6962 §2.1.1 and is checked with the
/// algorithm of RFC 9162 §2.1.3.2; it needs the leaf, its index, the tree
/// size and the root — not the set (§16.4: "positively verifiable without
/// possessing the set — even on a mobile device"). A proof holds
/// ⌈log2 n⌉ hashes: ~14 at 17,000 registrations (§16.4 "11 × ~10 hashes").
///
/// The leaves are the record IDs of the candidate registrations, sorted
/// ascending and unique (§16.4 "the sorted record IDs"); [MerkleTree]
/// sorts and refuses duplicates, so one set has exactly one root.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';

/// Bytes of one hash and of one leaf (a record ID).
const int kMerkleHashBytes = 32;

class MerkleTree {
  /// The leaves, sorted ascending, unique, 32 B each.
  final List<Uint8List> leaves;

  late final Uint8List root = _mth(0, leaves.length);

  MerkleTree._(this.leaves);

  /// The tree over [ids] (any order). Throws on a leaf that is not 32 B
  /// and on a duplicate: a set has no duplicates, and two equal leaves
  /// would give one set two roots.
  factory MerkleTree.of(Iterable<Uint8List> ids) {
    final sorted = [for (final id in ids) Uint8List.fromList(id)]
      ..sort(compareBytes);
    for (var i = 0; i < sorted.length; i++) {
      if (sorted[i].length != kMerkleHashBytes) {
        throw ArgumentError('a leaf must be $kMerkleHashBytes B');
      }
      if (i > 0 && compareBytes(sorted[i - 1], sorted[i]) == 0) {
        throw ArgumentError('duplicate leaf');
      }
    }
    return MerkleTree._(List.unmodifiable(sorted));
  }

  int get size => leaves.length;

  /// The index of [id] among the sorted leaves, or -1.
  int indexOf(Uint8List id) {
    var lo = 0;
    var hi = leaves.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final c = compareBytes(leaves[mid], id);
      if (c == 0) return mid;
      if (c < 0) {
        lo = mid + 1;
      } else {
        hi = mid - 1;
      }
    }
    return -1;
  }

  /// The audit path of the leaf at [index] (RFC 6962 §2.1.1 PATH).
  List<Uint8List> proof(int index) {
    if (index < 0 || index >= leaves.length) {
      throw RangeError.index(index, leaves, 'index');
    }
    return _path(index, 0, leaves.length);
  }

  List<Uint8List> _path(int m, int start, int n) {
    if (n <= 1) return [];
    final k = _split(n);
    if (m < k) {
      return [..._path(m, start, k), _mth(start + k, n - k)];
    }
    return [..._path(m - k, start + k, n - k), _mth(start, k)];
  }

  Uint8List _mth(int start, int n) {
    if (n == 0) return SodiumFFI().sha256(Uint8List(0));
    if (n == 1) return merkleLeafHash(leaves[start]);
    final k = _split(n);
    return merkleNodeHash(_mth(start, k), _mth(start + k, n - k));
  }
}

/// SHA-256(0x00 ‖ leaf).
Uint8List merkleLeafHash(Uint8List leaf) {
  final b = Uint8List(1 + leaf.length)..setRange(1, 1 + leaf.length, leaf);
  return SodiumFFI().sha256(b);
}

/// SHA-256(0x01 ‖ left ‖ right).
Uint8List merkleNodeHash(Uint8List left, Uint8List right) {
  final b = Uint8List(1 + left.length + right.length)
    ..[0] = 1
    ..setRange(1, 1 + left.length, left)
    ..setRange(1 + left.length, 1 + left.length + right.length, right);
  return SodiumFFI().sha256(b);
}

/// RFC 9162 §2.1.3.2: does [proof] show [leaf] at [index] in a tree of
/// [size] leaves with [root]? Never throws.
bool merkleVerify({
  required Uint8List leaf,
  required int index,
  required int size,
  required List<Uint8List> proof,
  required Uint8List root,
}) {
  if (index < 0 || index >= size) return false;
  if (leaf.length != kMerkleHashBytes || root.length != kMerkleHashBytes) {
    return false;
  }
  var fn = index;
  var sn = size - 1;
  var r = merkleLeafHash(leaf);
  for (final p in proof) {
    if (p.length != kMerkleHashBytes) return false;
    if (sn == 0) return false;
    if (fn & 1 == 1 || fn == sn) {
      r = merkleNodeHash(p, r);
      if (fn & 1 == 0) {
        while (fn & 1 == 0 && fn != 0) {
          fn >>= 1;
          sn >>= 1;
        }
      }
    } else {
      r = merkleNodeHash(r, p);
    }
    fn >>= 1;
    sn >>= 1;
  }
  return sn == 0 && compareBytes(r, root) == 0;
}

/// The largest power of two smaller than [n] (n ≥ 2).
int _split(int n) {
  var k = 1;
  while (k << 1 < n) {
    k <<= 1;
  }
  return k;
}

/// Lexicographic order of byte strings (shorter first on a common prefix).
int compareBytes(Uint8List a, Uint8List b) {
  final len = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < len; i++) {
    if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
  }
  return a.length - b.length;
}
