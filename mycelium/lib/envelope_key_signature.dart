/// The key signature of the tagged envelope (V4.2 §4.4.3 "The key signature",
/// §4.5.4 "Announcement and its mode", §8.2 "Day keys", §16.2.5 "Mixed
/// operation within 4.2"; D-161, owner S447 E-13 "Q2/3 Ja", E-14 Q2.2).
///
/// ── WHAT IT IS ───────────────────────────────────────────────────────────
/// The tag proves the message, never a key (§4.4.3): whoever holds `K_AB` can
/// tag. Where a tagged envelope must change keys the receiver holds — a new
/// KEM generation in the sender address, the day keys, a prekey batch — it
/// carries, in place of the mark [kEnvelopeTagMark], the mark
/// [kKeySignatureMark], the tag as before, and then Ed25519 (64 B) and
/// ML-DSA-65 (length 2 B, then the signature) over
///
/// ```
/// "cleona-key-statement/v1" ‖ sender address ‖ recipient identifier ‖ SHA-256(key fields)
/// ```
///
/// The key fields are the day keys and the batch the plaintext carries, in
/// their order on the wire, and empty where the envelope announces the
/// address alone. The signature covers NO content: the message stays
/// deniable (§4.4.3 "Cleona is deniable"); the receiver holds proof only that
/// the sender announced keys to it.
///
/// ── WHEN IT RIDES (sender) ───────────────────────────────────────────────
/// Only to a peer that showed the bit for signed key changes in a signed
/// capability notice ([EnvelopeKeyChanges]); every other peer gets exactly
/// the form it got before (a reader of 4.2.8/4.2.9 refuses `0xFFFE` as "signature
/// does not fit"). To such a peer it rides on every envelope that carries a
/// KEM generation the peer has not acknowledged yet ([PostBox.carriesKeyStateTo],
/// the rule of the chain, §4.5.4), and on every envelope that names key
/// fields — the day-key message (§8.2). A prekey batch (§4.6) joins the key
/// fields once an envelope carries one (U-0, not built).
///
/// ── THE SIGNED FORM ON REQUEST ───────────────────────────────────────────
/// The capability notice goes in the signed form (§16.2.5): the bit counts
/// only from a signed notice. The application hands such a delivery to the
/// node inside [envelopeSignedWhile]; the delivery keeps the signed form on
/// every later sending under its identifier ([envelopeShipped]).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/address.dart';
import 'package:mycelium/envelope.dart' show EnvelopeBroken;
import 'package:mycelium/envelope_tag.dart';
import 'package:mycelium/post_box.dart';

/// The value in the signature-length field that marks the tagged form with
/// a key signature (§4.4.3). Like `0xFFFF` it exceeds the ML-DSA-65 length,
/// so a reader of 4.2.8/4.2.9 refuses it.
const int kKeySignatureMark = 0xFFFE;

/// An [EnvelopePairs] that knows which peers have shown the bit for signed
/// key changes in a signed capability notice (§16.2.5, D-161): a tagged
/// envelope from one changes no key the receiver holds unless a key
/// signature covers it (§4.4.3), and an envelope to one bears the key
/// signature where the norm asks for it. A separate interface, like
/// `EnvelopeTagHeld`, so that every other pairs stays as is.
abstract interface class EnvelopeKeyChanges {
  bool keyChangesSigned(Address peer);
}

final SodiumFFI _na = SodiumFFI();
final Uint8List _context =
    Uint8List.fromList(utf8.encode('cleona-key-statement/v1'));

/// What both signatures cover (§4.4.3).
Uint8List keyStatement(
        Address sender, Uint8List recipientIdentifier, Uint8List keyFields) =>
    _statement(sender, recipientIdentifier, _na.sha256(keyFields));

Uint8List _statement(
    Address sender, Uint8List recipientIdentifier, Uint8List fieldsDigest) {
  final b = BytesBuilder()
    ..add(_context)
    ..add(sender.toBytes())
    ..add(recipientIdentifier)
    ..add(fieldsDigest);
  return b.toBytes();
}

/// The key signature `Ed25519 64 ‖ length 2 ‖ ML-DSA-65` for an envelope from
/// [sender] to [recipient], or `null` where none is due: [recipient] has not
/// shown the bit, or the envelope names no [keyFields] and carries no KEM
/// generation [recipient] has not acknowledged.
Uint8List? keySignatureFor(
    PostBox sender, Address recipient, Uint8List? keyFields) {
  final shown = switch (envelopePairsOf(sender)) {
    final EnvelopeKeyChanges k => k.keyChangesSigned(recipient),
    _ => false,
  };
  if (!shown) return null;
  if (keyFields == null && !sender.carriesKeyStateTo(recipient)) return null;
  final s = sender.sign(keyStatement(
      sender.address, recipient.identifier, keyFields ?? Uint8List(0)));
  return (BytesBuilder()
        ..add(s.ed)
        ..add((ByteData(2)..setUint16(0, s.dsa.length, Endian.big))
            .buffer
            .asUint8List())
        ..add(s.dsa))
      .toBytes();
}

/// A key signature read from [inside] at [p]: both signatures and the
/// position behind them. Throws [EnvelopeBroken] where it does not fit.
typedef KeySignature = ({Uint8List ed, Uint8List dsa, int end});

KeySignature keySignatureRead(Uint8List inside, int p) {
  if (p + 64 + 2 > inside.length) {
    throw EnvelopeBroken('key signature does not fit into the envelope');
  }
  final ed = Uint8List.fromList(Uint8List.sublistView(inside, p, p + 64));
  final n = ByteData.sublistView(inside).getUint16(p + 64, Endian.big);
  final from = p + 64 + 2;
  if (n > OqsFFI.mlDsaSignatureLength || from + n > inside.length) {
    throw EnvelopeBroken('key signature does not fit into the envelope');
  }
  final dsa = Uint8List.fromList(Uint8List.sublistView(inside, from, from + n));
  return (ed: ed, dsa: dsa, end: from + n);
}

/// What `Envelope.open` returns: the plaintext, the accepted sender, whether
/// the envelope was the tagged form, and whether a key signature that held
/// covers the sender's keys (§4.4.3) — then [keyProofOf] of it as `keyProof`.
typedef Opened = ({
  Uint8List plaintext,
  Address sender,
  bool tagged,
  bool keySigned,
  Uint8List? keyProof
});

/// The key fields [read] finds in [plaintext]; empty where it finds none or
/// the plaintext does not read (then a signature over fields does not hold).
Uint8List keyFieldsIn(
    Uint8List? Function(Uint8List)? read, Uint8List plaintext) {
  try {
    return read?.call(plaintext) ?? Uint8List(0);
  } on Object {
    return Uint8List(0);
  }
}

/// Whether [sig] holds — Ed25519 AND ML-DSA-65 under [sender]'s signing part —
/// over the statement for [recipientIdentifier] and [keyFields].
bool keySignatureHolds(KeySignature sig, Address sender,
    Uint8List recipientIdentifier, Uint8List keyFields) {
  return _holds(
      sig, sender, keyStatement(sender, recipientIdentifier, keyFields));
}

bool _holds(KeySignature sig, Address sender, Uint8List statement) =>
    _na.verifyEd25519(statement, sig.ed, sender.ed25519Pk) &&
    (OqsFFI()..init()).mlDsaVerify(statement, sig.dsa, sender.mlDsaPk);

/// What another own device needs to check [sig] of [sender] itself (§14.2,
/// §4.4.3): `state 8 ‖ SHA-256(key fields) 32 ‖ Ed25519 64 ‖ length 2 ‖
/// ML-DSA-65`. The signed statement names the recipient IDENTITY, so it holds
/// at each of its devices; it covers no content.
Uint8List keyProofOf(Address sender, Uint8List keyFields, KeySignature sig) =>
    (BytesBuilder()
          ..add((ByteData(8)..setInt64(0, sender.state, Endian.big))
              .buffer
              .asUint8List())
          ..add(_na.sha256(keyFields))
          ..add(sig.ed)
          ..add((ByteData(2)..setUint16(0, sig.dsa.length, Endian.big))
              .buffer
              .asUint8List())
          ..add(sig.dsa))
        .toBytes();

/// The address [held] becomes with the KEM part [x25519Pk], [mlKemPk] and the
/// `state` of [proof], if both signatures of [proof] hold for it under the
/// signing keys of [held] toward [recipientIdentifier]; otherwise `null`.
Address? keyProofAddress(Address held, Uint8List x25519Pk, Uint8List mlKemPk,
    Uint8List recipientIdentifier, Uint8List proof) {
  if (proof.length < 40 ||
      x25519Pk.length != 32 ||
      mlKemPk.length != OqsFFI.mlKemPublicKeyLength) {
    return null;
  }
  final state = ByteData.sublistView(proof).getInt64(0, Endian.big);
  if (state <= 0) return null;
  final KeySignature sig;
  try {
    sig = keySignatureRead(proof, 40);
  } on EnvelopeBroken {
    return null;
  }
  if (sig.end != proof.length) return null;
  final fresh = held.withKem(x25519Pk, mlKemPk, state);
  final digest = Uint8List.fromList(Uint8List.sublistView(proof, 8, 40));
  return _holds(sig, fresh, _statement(fresh, recipientIdentifier, digest))
      ? fresh
      : null;
}

final Expando<bool> _signedNow = Expando('envelope signed now');
final Expando<bool> _signed = Expando('delivery signed');
final Expando<int> _stateCarried = Expando('own state carried');

/// Runs [send]: every delivery [box] hands to the node meanwhile goes in the
/// signed form (§16.2.5, the capability notice), now and on every later
/// sending under its identifier. [send] must hand over synchronously.
T envelopeSignedWhile<T>(PostBox box, T Function() send) {
  _signedNow[box] = true;
  try {
    return send();
  } finally {
    _signedNow[box] = null;
  }
}

/// `Messages.ship`, before sealing [delivery] (an `Outbound`) of [me]: notes
/// the own `state` its envelope carries, for its receipt
/// ([envelopeStateArrived]), and returns whether it goes in the signed form.
bool envelopeShipped(PostBox me, Object delivery) {
  _stateCarried[delivery] = me.address.state;
  if (_signedNow[me] ?? false) _signed[delivery] = true;
  return _signed[delivery] ?? false;
}

/// The receipt of [delivery] from [peer] arrived: [peer] holds the KEM
/// generation the envelope carried (§4.5.4 "until the contact has
/// acknowledged an envelope that carried the new generation").
void envelopeStateArrived(PostBox me, Object delivery, Address peer) {
  final state = _stateCarried[delivery];
  if (state != null) me.keyStateAcked(peer, state);
}
