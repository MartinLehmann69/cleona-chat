// The ML-KEM share of a call's key exchange, and WHICH key it was sealed to
// (S442 V-1, owner decision E-13 "V-1 a").
//
// ── THE FINDING ───────────────────────────────────────────────────────────
//
// Every share of the call key exchange (§17.1: "hybrid X25519 + ML-KEM-768
// key exchange") is encapsulated to the STORED ML-KEM key of the contact.
// Right after the contact has rotated (§4.5.4, every 7 days), that copy is the
// key from before the rotation until the announcement is harvested. The
// receiving side decapsulated with its CURRENT key only — and ML-KEM does not
// fail on a wrong key: FIPS 203 implicit rejection returns a pseudo-random
// secret instead. The two sides derived different `call_key`s, every Plane D
// frame failed the AEAD in silence, and the punch window ran out after 30 s
// (field log 25.11.2026, `mycelium/berichte/S442-RCA-VIDEOANRUF-EIERPHONE-PIXEL.md`).
//
// §4.5.4 ("Routine KEM rotation — retention of the previous keys") already
// demands the remedy for every sealed unit: "the receiver first attempts
// unsealing with the current keys and, if that yields nothing, with the
// previous ones … so that senders who have not yet harvested the announcement
// keep getting through". With ML-KEM "yields nothing" cannot be observed, so
// the share NAMES its key: 4 B of SHA-256 over the public key it was sealed
// to. The receiver takes the key with that name.
//
// ── WHAT A 4.2.8 / 4.2.9 DEVICE DOES ──────────────────────────────────────
//
// It neither writes nor reads the name (a protobuf field it does not know is
// skipped). A share without a name is decapsulated with the current key —
// exactly what those versions do; nothing changes for them.

import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/identity/identity_context.dart';
import 'package:cleona/core/util/hex.dart';

/// Length of the key name carried next to an ML-KEM ciphertext.
const int kCallKemKeyIdLength = 4;

/// The name of an ML-KEM public key: the first 4 B of SHA-256 over it.
///
/// 4 B are enough: it only has to tell the current key from the ONE previous
/// key this identity holds (§4.5.4 "Exactly one previous generation is
/// retained") — a 2^-32 chance that two such keys share a name.
Uint8List callKemKeyId(Uint8List publicKey) =>
    Uint8List.sublistView(SodiumFFI().sha256(publicKey), 0, kCallKemKeyIdLength);

/// The public key inside an ML-KEM-768 secret key, or `null` if [secretKey]
/// does not have the ML-KEM-768 length.
///
/// FIPS 203 §7.1 (ML-KEM.KeyGen): the decapsulation key is
/// `dk = dk_PKE ‖ ek ‖ H(ek) ‖ z`, with `dk_PKE` 384·k = 1152 B and `ek`
/// (the public key) 1184 B for k = 3. The identity keeps the previous
/// generation as its secret key only (`IdentityContext.previousMlKemSk`);
/// reading the public key out of it names that generation without storing
/// anything new. Should a library ever lay the key out differently, the name
/// of the previous key simply never matches and the receiver falls back to
/// its current key — the behaviour before this file (`smoke_call_kem_rotation`
/// checks the layout against a freshly generated pair).
Uint8List? mlKemPublicKeyOfSecretKey(Uint8List secretKey) {
  if (secretKey.length != OqsFFI.mlKemSecretKeyLength) return null;
  const start = 384 * 3;
  return Uint8List.fromList(
      secretKey.sublist(start, start + OqsFFI.mlKemPublicKeyLength));
}

/// One ML-KEM share of a call, sealed to a peer's public key.
final class CallKemShare {
  final Uint8List ciphertext;
  final Uint8List sharedSecret;

  /// [callKemKeyId] of the key the share was sealed to — goes on the wire
  /// next to [ciphertext].
  final Uint8List keyId;

  const CallKemShare(this.ciphertext, this.sharedSecret, this.keyId);
}

/// Encapsulates to [peerPublicKey] and names the key it used.
///
/// Throws what `OqsFFI.mlKemEncapsulate` throws; the callers already catch
/// and log that.
CallKemShare encapsulateCallKem(Uint8List peerPublicKey) {
  final kem = OqsFFI().mlKemEncapsulate(peerPublicKey);
  return CallKemShare(
      kem.ciphertext, kem.sharedSecret, callKemKeyId(peerPublicKey));
}

/// Which of the own keys [decapsulateCallKem] took.
enum CallKemKeyChoice {
  /// The share named the current key.
  current,

  /// The share named the previous key (the sender had not yet harvested the
  /// rotation announcement, §4.5.4).
  previous,

  /// The share named no key (a 4.2.8/4.2.9 sender): current key, as before.
  unnamed,

  /// The share named a key this identity does not hold (any more): current
  /// key, as before — and a warning, because the call key will differ.
  unknown,
}

/// Decapsulates [ciphertext] with the own key that [keyId] names — current or
/// previous (§4.5.4). An empty [keyId] means "not named": current key.
///
/// [note] receives one line when the choice is worth a log line: the previous
/// key was used (info), or the name matched no held key (warning). Nothing
/// for the ordinary case.
///
/// Throws what `OqsFFI.mlKemDecapsulate` throws; the callers already catch
/// and log that.
({Uint8List secret, CallKemKeyChoice choice}) decapsulateCallKem({
  required IdentityContext identity,
  required Uint8List ciphertext,
  required List<int> keyId,
  required String peer,
  void Function(String line)? info,
  void Function(String line)? warn,
}) {
  final choice = chooseCallKemKey(
    keyId: keyId,
    currentPublicKey: identity.mlKemPublicKey,
    previousSecretKey: identity.previousMlKemSk,
  );
  final Uint8List secretKey;
  switch (choice) {
    case CallKemKeyChoice.previous:
      secretKey = identity.previousMlKemSk!;
      info?.call('ML-KEM share from $peer names the previous key '
          '${bytesToHex(Uint8List.fromList(keyId))} — the sender has not yet '
          'harvested the rotation; decapsulating with the previous key '
          '(§4.5.4)');
      break;
    case CallKemKeyChoice.unknown:
      secretKey = identity.mlKemSecretKey;
      warn?.call('ML-KEM share from $peer names key '
          '${bytesToHex(Uint8List.fromList(keyId))}, which is neither the '
          'current nor the previous key — decapsulating with the current key; '
          'the call key will most likely differ from the peer\'s');
      break;
    case CallKemKeyChoice.current:
    case CallKemKeyChoice.unnamed:
      secretKey = identity.mlKemSecretKey;
      break;
  }
  return (
    secret: OqsFFI().mlKemDecapsulate(ciphertext, secretKey),
    choice: choice,
  );
}

/// The choice behind [decapsulateCallKem], without any key material use.
CallKemKeyChoice chooseCallKemKey({
  required List<int> keyId,
  required Uint8List currentPublicKey,
  required Uint8List? previousSecretKey,
}) {
  if (keyId.isEmpty) return CallKemKeyChoice.unnamed;
  if (_same(keyId, callKemKeyId(currentPublicKey))) {
    return CallKemKeyChoice.current;
  }
  if (previousSecretKey != null) {
    final previousPk = mlKemPublicKeyOfSecretKey(previousSecretKey);
    if (previousPk != null && _same(keyId, callKemKeyId(previousPk))) {
      return CallKemKeyChoice.previous;
    }
  }
  return CallKemKeyChoice.unknown;
}

bool _same(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
