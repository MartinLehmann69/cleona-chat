/// The signed bundle request (0) — v4_2 §15.1 "Two forms of the bundle
/// request", "When a node answers", "The timestamp bounds replay"; §15.11
/// point 1; §15.12 (owner S436 E-9, 22.11.2026: build sender and receiver).
///
/// | Field | Bytes | |
/// |---|---|---|
/// | type | 1 | `0x01` |
/// | random value | 16 | echoed in the bundle (1) |
/// | reply code | 16 | zeros when the requester has no fixed neighbour |
/// | requester's fixed neighbour | 19 | type + address + port (u16 LE), an IPv4 address padded with zeros; type 0 when none |
/// | sender identifier | 32 | the identifier of §4.1 |
/// | timestamp | 4 | Unix seconds, u32 LE |
/// | Ed25519 signature | 64 | over the domain label and the 88 preceding bytes |
///
/// 152 B. "The forms are told apart by length alone: 17, 40 and 52 bytes are
/// the anonymous form, 152 the signed one" — the anonymous reader
/// (`first_contact_plea.dart`) never sees this one.
///
/// ── THE WAY BACK (owner S450 E-5, 02.12.2026: RB-1 a) ───────────────────
///
/// "The signed form carries the same way back, always in its fixed place and
/// under its signature, and the bundle goes back by it — never under the
/// pair's code: after a recovery the forwarders may still give that code to
/// the lost device" (§15.1 "The way back for the bundle"). Until S450 the
/// form was 117 B without it, and the answer under the pair's code reached
/// the lost device (`berichte/S450-RCA-RB-MYCELIUM.md` RB-1). The way back
/// lies under the signature: a forwarder that rewrote it would break it.
///
/// ── THE DOMAIN LABEL (owner S437 E-6, 23.11.2026: "2 b") ────────────────
///
/// The signature covers `mycelium-bundle-plea-1` ‖ the 88 bytes
/// ([bundlePleaSignedData]), not the bare 88 bytes: a signature of the
/// identity's Ed25519 key over these bytes can then never be taken for a
/// signature of another purpose, and none of another purpose for this one
/// (the bundle itself signs `mycelium-bundle-1` ‖ …, `bundle.dart`). The
/// label is not on the wire — the line stays 152 B. Free to change because
/// no released version builds or reads the signed form (4.2.8 `bfedf270`,
/// 4.2.9 `ea993eeb2`).
///
/// ── WHO SENDS IT, AND WHY ───────────────────────────────────────────────
///
/// A party that is already a contact and lost the stored bundle — a device
/// restored from the recovery bundle holds per contact only the founding
/// Ed25519 key and `s_AB` (§13.3.2), no KEM key, and can seal nothing to it
/// before the contact writes (§13.2.1). The signed request fetches the
/// contact's current keys at once: "Without the second condition an
/// established contact that lost its stored copy of the bundle could never
/// get it back" (§15.1).
///
/// ── WHAT AN OLDER 4.2 RECEIVER DOES WITH IT ──────────────────────────────
///
/// 4.2.8 (`bfedf270`) and 4.2.9 (`ea993eeb2`) read only {17, 40, 52}: with a
/// standing invitation `bundlePleaRead` throws and the node logs
/// "discarded — …"; without one it logs "belongs to no joining and no
/// invitation — discarded". No answer, no crash — what §15.1 asks for "any
/// other length". Owner S436 E-9: no capability bit.
///
/// ── AFTER A ROTATION: THE CHAINED FORM (S449 K-3) ───────────────────────
///
/// A device that locked the others out rotates at the takeover (§13.6, K-2
/// a); the contacts that still wait for their anchor hold the keys of the
/// bundle, not the new ones. Like every envelope until acknowledged (§4.5.4,
/// §13.6 "the chain with the announcement and every envelope", §14.4, D-161
/// rule A), the request of a rotated sender carries its current signing
/// keys and its rotation chain behind the 152 bytes: Ed25519 32 ‖ ML-DSA-65
/// 1,952 ‖ chain (`RotationChain.toWire`, `K_n` left out). The signature
/// stays over the 88 bytes and is made with the current key; the receiver
/// takes it when it verifies against the stored key, or against the
/// current keys whose chain holds from the identifier and passes through
/// the stored keys. 4.2.8 and 4.2.9 read neither signed form (above): the
/// longer one is discarded the same way — nothing they read changes.
library;

import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/identity/rotation_chain.dart';
import 'package:mycelium/card_address.dart' show CardAddress, CardAddressType;
import 'package:mycelium/envelope.dart' show Address, PostBox;
import 'package:mycelium/first_contact.dart' show FirstContactError, PacketKind;

/// Length of the signed form (§15.1, §15.12).
const int kBundlePleaSignedLength = 152;

/// A signed request whose timestamp lies further than this from the
/// receiver's clock is discarded (§15.1, §15.12 "± 300 s").
const int kBundlePleaClockWindowSeconds = 300;

/// The fixed place of the way back: reply code 16 ‖ neighbour 19 (§15.1).
const int _wayBackLength = 16 + 19;

/// The 88 bytes in front of the signature.
const int _signedLength = 1 + 16 + _wayBackLength + 32 + 4;

/// The domain label in front of the 88 bytes the signature covers (owner
/// S437 E-6) — used for nothing else.
final Uint8List _domain = utf8.encode('mycelium-bundle-plea-1');

/// What the Ed25519 signature of a signed bundle request covers: the domain
/// label ‖ the 88 bytes [head] in front of the signature. Signing and
/// checking both go through here.
Uint8List bundlePleaSignedData(Uint8List head) {
  if (head.length != _signedLength) {
    throw ArgumentError(
        'signed head must have $_signedLength B, has ${head.length}');
  }
  return (BytesBuilder()
        ..add(_domain)
        ..add(head))
      .toBytes();
}

/// The fields of a signed bundle request. [replyCode] and [neighbour] are
/// the way back — both `null` when the requester named none (§15.1).
typedef SignedPlea = ({
  Uint8List randomValue,
  Uint8List? replyCode,
  CardAddress? neighbour,
  Uint8List identifier,
  int unixSeconds,
});

/// The signed bundle request of [me] with the 16-byte [randomValue] at
/// [unixSeconds], signed with [me]'s current Ed25519 key. [replyCode] and
/// [neighbour] are the way back (§15.1): the one-time code registered at
/// the own fixed neighbour [neighbour]; without both, zeros. A rotated [me]
/// appends its current signing keys and its chain (the chained form, file
/// head): a contact that still holds an earlier key follows the chain.
Uint8List bundlePleaSignedBuild(
    PostBox me, Uint8List randomValue, int unixSeconds,
    {Uint8List? replyCode, CardAddress? neighbour}) {
  final plain = _bundlePleaSignedPlain(
      me, randomValue, unixSeconds, replyCode, neighbour);
  final a = me.address;
  if (!a.rotated) return plain;
  return (BytesBuilder()
        ..add(plain)
        ..add(a.ed25519Pk)
        ..add(a.mlDsaPk)
        ..add(a.chain.toWire()))
      .toBytes();
}

/// Is [data] a signed bundle request — the plain form (152 B) or the
/// chained one (longer)? The anonymous forms (17, 40, 52 B) never are.
bool isBundlePleaSigned(Uint8List data) =>
    data.isNotEmpty &&
    data[0] == PacketKind.bundlePlea.code &&
    data.length >= kBundlePleaSignedLength;

/// The way back in its fixed place: reply code 16 ‖ type 1 ‖ address padded
/// to 16 ‖ port u16 LE (as `addressWrite`); all zeros without a neighbour.
void _wayBackWrite(BytesBuilder b, Uint8List? code, CardAddress? n) {
  if (code == null || n == null) {
    b.add(Uint8List(_wayBackLength));
    return;
  }
  if (code.length != 16) {
    throw ArgumentError('reply code must have 16 B, has ${code.length}');
  }
  b
    ..add(code)
    ..addByte(n.kind.byteValue)
    ..add(n.address)
    ..add(Uint8List(16 - n.address.length))
    ..addByte(n.port & 0xFF)
    ..addByte((n.port >> 8) & 0xFF);
}

/// The way back of [packet] (bytes 17..52) — `null` for type 0 or an
/// all-zero reply code. Throws [FirstContactError] on an unknown type or a
/// padding that is not zero.
({Uint8List code, CardAddress neighbour})? _wayBackRead(Uint8List packet) {
  const at = 17 + 16;
  final type = packet[at];
  if (type == 0) return null;
  final kind = CardAddressType.fromByte(type);
  if (kind == null) {
    throw FirstContactError('signed bundle request: unknown address type '
        '$type of the fixed neighbour');
  }
  for (var i = at + 1 + kind.addressLength; i < at + 17; i++) {
    if (packet[i] != 0) {
      throw FirstContactError('signed bundle request: padding of the fixed '
          'neighbour\'s address is not zero');
    }
  }
  final code = Uint8List.sublistView(packet, 17, at);
  if (code.every((x) => x == 0)) return null;
  return (
    code: code,
    neighbour: CardAddress(
        Uint8List.sublistView(packet, at + 1, at + 1 + kind.addressLength),
        packet[at + 17] | (packet[at + 18] << 8)),
  );
}

Uint8List _bundlePleaSignedPlain(PostBox me, Uint8List randomValue,
    int unixSeconds, Uint8List? replyCode, CardAddress? neighbour) {
  if (randomValue.length != 16) {
    throw ArgumentError(
        'random value must have 16 B, has ${randomValue.length}');
  }
  final b = BytesBuilder()
    ..addByte(PacketKind.bundlePlea.code)
    ..add(randomValue);
  _wayBackWrite(b, replyCode, neighbour);
  final head = (b
        ..add(me.address.identifier)
        ..add((ByteData(4)..setUint32(0, unixSeconds, Endian.little))
            .buffer
            .asUint8List()))
      .toBytes();
  return (BytesBuilder()
        ..add(head)
        ..add(me.signEd25519(bundlePleaSignedData(head))))
      .toBytes();
}

/// Reads a signed bundle request — throws [FirstContactError] on any other
/// kind or length, or on a broken way back.
SignedPlea bundlePleaSignedRead(Uint8List packet) {
  if (!isBundlePleaSigned(packet)) {
    throw FirstContactError('signed bundle request has ${packet.length} B, '
        'expected $kBundlePleaSignedLength');
  }
  const id = 17 + _wayBackLength;
  final back = _wayBackRead(packet);
  return (
    randomValue: Uint8List.sublistView(packet, 1, 17),
    replyCode: back?.code,
    neighbour: back?.neighbour,
    identifier: Uint8List.sublistView(packet, id, id + 32),
    unixSeconds: ByteData.sublistView(packet, id + 32, id + 36)
        .getUint32(0, Endian.little),
  );
}

/// Why [packet] is NOT answered — or `null` if it is: "the request is in the
/// signed form, its identifier belongs to a stored contact, and the
/// signature verifies against that contact's stored Ed25519 key", within
/// [kBundlePleaClockWindowSeconds] of [nowSeconds] (§15.1). [held] is the
/// stored contact the identifier names, `null` for none.
String? bundlePleaSignedRefusal(
    Uint8List packet, Address? held, int nowSeconds) {
  final p = bundlePleaSignedRead(packet);
  final off = (nowSeconds - p.unixSeconds).abs();
  if (off > kBundlePleaClockWindowSeconds) {
    return 'timestamp $off s off the own clock, more than '
        '$kBundlePleaClockWindowSeconds s';
  }
  if (held == null) return 'its identifier belongs to no stored contact';
  final data =
      bundlePleaSignedData(Uint8List.sublistView(packet, 0, _signedLength));
  final sig = Uint8List.sublistView(
      packet, _signedLength, kBundlePleaSignedLength);
  final sodium = SodiumFFI();
  if (sodium.verifyEd25519(data, sig, held.ed25519Pk)) return null;
  if (packet.length == kBundlePleaSignedLength) {
    return 'the signature does not verify against the contact\'s stored '
        'Ed25519 key';
  }
  // The chained form (S449 K-3): the current keys, whose chain holds from
  // the identifier and passes through the stored keys, made the signature.
  const keysLength = 32 + OqsFFI.mlDsaPublicKeyLength;
  if (packet.length < kBundlePleaSignedLength + keysLength + 1) {
    return 'chained form too short (${packet.length} B)';
  }
  var at = kBundlePleaSignedLength;
  final ed = Uint8List.fromList(Uint8List.sublistView(packet, at, at += 32));
  final dsa = Uint8List.fromList(
      Uint8List.sublistView(packet, at, at += OqsFFI.mlDsaPublicKeyLength));
  final current = ChainKeys(ed, dsa);
  final RotationChain chain;
  try {
    chain = RotationChain.fromWire(Uint8List.sublistView(packet, at), current);
  } on RotationChainError catch (e) {
    return 'chain unreadable: ${e.reason}';
  }
  if (!chain.passesThrough(held.signingKeys)) {
    return 'the chain does not pass through the contact\'s stored keys';
  }
  if (!sodium.verifyEd25519(data, sig, ed)) {
    return 'the signature does not verify against the chain\'s current key';
  }
  if (!chain.holds(p.identifier, current)) {
    return 'the chain does not hold from the identifier';
  }
  return null;
}
