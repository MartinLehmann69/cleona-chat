import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/secure_memory.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:meta/meta.dart';

/// The crypto of the envelope forms with a selector (§4.3 "Domain
/// separation", "PQ cadence", "Wire format"; §4.6 item 2).
///
/// Pure computation, no state and no wire layout: the envelope packs the
/// parts of [PrekeySealed] (§4.3 "Wire format"), the stock keeps the keys
/// and the `ss_n` (§4.6). The identity form (version 2) stays in
/// `per_message_kem.dart`.

/// The version byte of the forms with a selector (§4.3 "Wire format").
abstract final class PrekeyForm {
  /// Selector and capsule: against a one-time prekey until the batch's
  /// capsule is acknowledged, and against the identity keys (stage 3).
  static const int withCapsule = 3;

  /// Selector, no capsule: against a one-time prekey whose capsule the peer
  /// has been shown to hold.
  static const int withoutCapsule = 4;
}

/// A batch's capsule as its sender formed it (§4.3 "PQ cadence"): the
/// ML-KEM ciphertext and one `ss_n` per key of the batch. `ss_pq` is gone.
///
/// [take] hands out `ss_n` once; [sealToPrekey] erases it with the sealing
/// (P-1), so whatever this object still holds opens nothing sent yet.
class BatchCapsule {
  final Uint8List capsule;
  final int firstIndex;
  final Map<int, Uint8List> keySecrets;
  BatchCapsule(this.capsule, this.firstIndex, this.keySecrets);

  /// Removes and returns `ss_n` for key [index], or null if already taken.
  Uint8List? take(int index) => keySecrets.remove(index);

  /// Zeroes every `ss_n` still held (batch discarded unused).
  void erase() {
    SecureMemory.zeroAll(keySecrets.values.toList());
    keySecrets.clear();
  }
}

/// What a sealing produces. Public parts only — no secret leaves a sealing.
class PrekeySealed {
  final int version;
  final Uint8List selector;
  final Uint8List ephemeralPk;
  final Uint8List? capsule;
  final Uint8List nonce;
  final Uint8List ciphertext;
  const PrekeySealed({
    required this.version,
    required this.selector,
    required this.ephemeralPk,
    required this.capsule,
    required this.nonce,
    required this.ciphertext,
  });
}

/// One one-time prekey of the receiver's own stock (§4.6 item 2).
///
/// [keySecrets]: `ss_n` for this key from every capsule taken in earlier —
/// more than one where several devices of the peer formed their own capsule
/// for the same batch (§14.3). [batchMlKemSecretKey]: null once the batch's
/// ML-KEM secret is deleted; a carried capsule then opens nothing.
class OneTimeCandidate {
  final int index;
  final int batchFirstIndex;
  final Uint8List publicKey;
  final Uint8List secretKey;
  final Uint8List? batchMlKemSecretKey;
  final List<Uint8List> keySecrets;
  const OneTimeCandidate({
    required this.index,
    required this.batchFirstIndex,
    required this.publicKey,
    required this.secretKey,
    this.batchMlKemSecretKey,
    this.keySecrets = const [],
  });
}

/// One generation of the receiver's identity KEM keys (§4.5.4: current and
/// previous). [x25519Pk] is what the selector is computed over (§4.6 item 2).
class IdentityCandidate {
  final Uint8List x25519Pk;
  final Uint8List x25519Sk;
  final Uint8List mlKemSk;
  const IdentityCandidate({
    required this.x25519Pk,
    required this.x25519Sk,
    required this.mlKemSk,
  });

  /// From the secret parts alone (`PostBox.kemOpeners` hands out no public
  /// part): the X25519 public key is `X25519(sk, 9)`.
  factory IdentityCandidate.fromSecrets(
          {required Uint8List x25519Sk, required Uint8List mlKemSk}) =>
      IdentityCandidate(
        x25519Pk: SodiumFFI().x25519ScalarMult(x25519Sk, Uint8List(32)..[0] = 9),
        x25519Sk: x25519Sk,
        mlKemSk: mlKemSk,
      );
}

/// An opened envelope and the candidate that opened it.
///
/// [capsuleKeySecrets]: form 3 against a one-time prekey only — the 16 `ss_n`
/// derived from the carried capsule. They are returned only after the AEAD
/// held, so the caller takes a capsule in only under a proof (§4.6).
class PrekeyOpened {
  final Uint8List plaintext;
  final OneTimeCandidate? oneTime;
  final IdentityCandidate? identity;
  final Map<int, Uint8List>? capsuleKeySecrets;
  const PrekeyOpened(this.plaintext,
      {this.oneTime, this.identity, this.capsuleKeySecrets});
}

/// Sealing and opening of versions 3 and 4.
abstract final class PrekeyKem {
  static final _sodium = SodiumFFI();
  static final _oqs = OqsFFI();

  /// Keys per batch; part of the batch's wire form (§4.6 "Cost").
  static const int batchSize = 16;

  /// Selector length on the wire (§4.6 item 2).
  static const int selectorBytes = 4;

  /// `salt = SHA-256("cleona-msg-prekey/salt/v1")` (§4.3).
  static final Uint8List salt =
      _sodium.sha256(Uint8List.fromList(utf8.encode('cleona-msg-prekey/salt/v1')));

  /// `info` of `mk` (§4.3).
  static const String info = 'cleona-msg-prekey/v1';

  /// Prefix of the `info` of `ss_n`, followed by `n` as 4 B big endian (§4.3).
  static const String keyLabel = 'cleona-msg-prekey/key';

  static final Uint8List _infoBytes = Uint8List.fromList(utf8.encode(info));
  static final Uint8List _keyLabelBytes = Uint8List.fromList(utf8.encode(keyLabel));

  /// `sel = first 4 B of SHA-256(pk ‖ eph_pk)` (§4.3, §4.6 item 2).
  static Uint8List selector(Uint8List pk, Uint8List ephPk) {
    final h = _sodium.sha256(Uint8List.fromList([...pk, ...ephPk]));
    return Uint8List.fromList(h.sublist(0, selectorBytes));
  }

  static bool _selects(Uint8List sel, Uint8List pk, Uint8List ephPk) {
    if (sel.length != selectorBytes) return false;
    final s = selector(pk, ephPk);
    for (var i = 0; i < selectorBytes; i++) {
      if (s[i] != sel[i]) return false;
    }
    return true;
  }

  /// `ss_n = HKDF-SHA-256(ss_pq, salt, "cleona-msg-prekey/key" ‖ n)` (§4.3).
  static Uint8List keySecret(Uint8List ssPq, int index) {
    final label = Uint8List(_keyLabelBytes.length + 4)
      ..setRange(0, _keyLabelBytes.length, _keyLabelBytes);
    ByteData.sublistView(label).setUint32(_keyLabelBytes.length, index, Endian.big);
    return _sodium.hkdfSha256(ssPq, salt: salt, info: label, length: 32);
  }

  static Map<int, Uint8List> _keySecrets(Uint8List ssPq, int firstIndex) => {
        for (var n = firstIndex; n < firstIndex + batchSize; n++)
          n: keySecret(ssPq, n),
      };

  /// Sender, once per batch: encapsulates against the batch's ML-KEM key,
  /// derives `ss_n` for its 16 keys and erases `ss_pq` (§4.3 "PQ cadence").
  static BatchCapsule formCapsule(
      {required Uint8List batchMlKemPk, required int firstIndex}) {
    final kem = _oqs.mlKemEncapsulate(batchMlKemPk);
    try {
      return BatchCapsule(
          kem.ciphertext, firstIndex, _keySecrets(kem.sharedSecret, firstIndex));
    } finally {
      SecureMemory.zero(kem.sharedSecret);
    }
  }

  /// Receiver: the same 16 `ss_n` from a capsule (§4.3 "PQ cadence").
  static Map<int, Uint8List> keySecretsFromCapsule({
    required Uint8List capsule,
    required Uint8List batchMlKemSk,
    required int firstIndex,
  }) {
    final ssPq = _oqs.mlKemDecapsulate(capsule, batchMlKemSk);
    try {
      return _keySecrets(ssPq, firstIndex);
    } finally {
      SecureMemory.zero(ssPq);
    }
  }

  /// `mk = HKDF-SHA-256(ss ‖ dh, salt, info)` (§4.3).
  static Uint8List _messageKey(Uint8List ss, Uint8List dh) {
    final ikm = Uint8List(ss.length + dh.length)
      ..setRange(0, ss.length, ss)
      ..setRange(ss.length, ss.length + dh.length, dh);
    try {
      return _sodium.hkdfSha256(ikm, salt: salt, info: _infoBytes, length: 32);
    } finally {
      SecureMemory.zero(ikm);
    }
  }

  static PrekeySealed _seal(Uint8List plaintext, Uint8List pk, Uint8List ss,
      Uint8List? capsule) {
    final eph = _sodium.generateX25519KeyPair();
    final dh = _sodium.x25519ScalarMult(eph.secretKey, pk);
    final mk = _messageKey(ss, dh);
    try {
      final sel = selector(pk, eph.publicKey);
      final nonce = _sodium.generateNonce();
      final ct = _sodium.aesGcmEncrypt(plaintext, mk, nonce, ad: sel);
      return PrekeySealed(
        version: capsule == null ? PrekeyForm.withoutCapsule : PrekeyForm.withCapsule,
        selector: sel,
        ephemeralPk: eph.publicKey,
        capsule: capsule,
        nonce: nonce,
        ciphertext: ct,
      );
    } finally {
      // P-1: like `per_message_kem.dart:142` — nothing that opens the
      // envelope outlives the sealing.
      SecureMemory.zeroAll([eph.secretKey, dh, mk, ss]);
    }
  }

  /// Seals against one-time prekey n (stage 1). [keySecret] is `ss_n` and is
  /// zeroed here (P-1); with [capsule] the result is form 3, else form 4.
  static PrekeySealed sealToPrekey({
    required Uint8List plaintext,
    required Uint8List prekeyPublic,
    required Uint8List keySecret,
    Uint8List? capsule,
  }) =>
      _seal(plaintext, prekeyPublic, keySecret, capsule);

  /// Seals against the identity KEM keys with a selector (stage 3, version 3):
  /// a fresh capsule per envelope, `ss` = its ML-KEM secret (§4.3).
  static PrekeySealed sealToIdentity({
    required Uint8List plaintext,
    required Uint8List identityX25519Pk,
    required Uint8List identityMlKemPk,
  }) {
    final kem = _oqs.mlKemEncapsulate(identityMlKemPk);
    return _seal(plaintext, identityX25519Pk, kem.sharedSecret, kem.ciphertext);
  }

  static Uint8List? _attempt(PrekeySealed s, Uint8List ss, Uint8List dh) {
    final mk = _messageKey(ss, dh);
    try {
      return _sodium.aesGcmDecrypt(s.ciphertext, mk, s.nonce, ad: s.selector);
    } catch (_) {
      return null;
    } finally {
      SecureMemory.zero(mk);
    }
  }

  static bool _wellFormed(PrekeySealed s) {
    if (s.selector.length != selectorBytes || s.ephemeralPk.length != 32) return false;
    if (s.nonce.length != 12) return false;
    if (s.version == PrekeyForm.withCapsule) {
      return s.capsule?.length == OqsFFI.mlKemCiphertextLength;
    }
    return s.version == PrekeyForm.withoutCapsule && s.capsule == null;
  }

  /// Opens a form 3 or 4 envelope, or returns null — silently, one answer
  /// for every failure (§4.3 "Error behavior"). Only candidates the selector
  /// names are tried; the AEAD decides (§4.6 item 2). Nothing is deleted
  /// here: deleting `sk_n` after storing is the stock's job (§4.6 item 3).
  static PrekeyOpened? open({
    required PrekeySealed sealed,
    List<OneTimeCandidate> oneTime = const [],
    List<IdentityCandidate> identity = const [],
  }) {
    if (!_wellFormed(sealed)) return null;
    final eph = sealed.ephemeralPk;
    for (final c in oneTime) {
      if (!_selects(sealed.selector, c.publicKey, eph)) continue;
      final dh = _sodium.x25519ScalarMult(c.secretKey, eph);
      try {
        final capsule = sealed.capsule;
        if (capsule != null) {
          final mlKemSk = c.batchMlKemSecretKey;
          if (mlKemSk == null) continue;
          final all = keySecretsFromCapsule(
              capsule: capsule, batchMlKemSk: mlKemSk, firstIndex: c.batchFirstIndex);
          final ss = all[c.index];
          final p = ss == null ? null : _attempt(sealed, ss, dh);
          if (p != null) return PrekeyOpened(p, oneTime: c, capsuleKeySecrets: all);
          SecureMemory.zeroAll(all.values.toList());
        } else {
          for (final ss in c.keySecrets) {
            final p = _attempt(sealed, ss, dh);
            if (p != null) return PrekeyOpened(p, oneTime: c);
          }
        }
      } finally {
        SecureMemory.zero(dh);
      }
    }
    final capsule = sealed.capsule;
    if (capsule == null) return null;
    for (final g in identity) {
      if (!_selects(sealed.selector, g.x25519Pk, eph)) continue;
      final dh = _sodium.x25519ScalarMult(g.x25519Sk, eph);
      final ss = _oqs.mlKemDecapsulate(capsule, g.mlKemSk);
      try {
        final p = _attempt(sealed, ss, dh);
        if (p != null) return PrekeyOpened(p, identity: g);
      } finally {
        SecureMemory.zeroAll([dh, ss]);
      }
    }
    return null;
  }

  /// The AEAD alone, without the selector preselection — for the smoke that
  /// shows the selector is bound as associated data.
  @visibleForTesting
  static Uint8List? attemptForTest({
    required PrekeySealed sealed,
    required Uint8List keySecret,
    required Uint8List x25519Sk,
  }) {
    final dh = _sodium.x25519ScalarMult(x25519Sk, sealed.ephemeralPk);
    try {
      return _attempt(sealed, keySecret, dh);
    } finally {
      SecureMemory.zero(dh);
    }
  }
}
