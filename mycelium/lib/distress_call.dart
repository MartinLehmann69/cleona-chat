/// The distress call — stage 2 of recovery (v4_2 §13.4.2, §13.4.5,
/// §13.4.6; D-160). The codec only: building, the holders' check by form,
/// and the contact's full check. It sends nothing and keeps nothing.
///
/// ── THE FORMAT (version 1, §13.4.2) ───────────────────────────────────────
///
/// ```
/// open   : version (1) | issue minute (4, BE, UTC minutes since 1970-01-01)
///          | salt (16) | tag (16)                                    = 37 B
/// sealed : AES-256-GCM under body_key, nonce zero (the key seals once):
///          letter key X25519 (32) | ML-KEM-768 (1,184) | code (16)
///          | difficulty (1) | holders: count (1, 1 to 3), per holder
///          type (1) + address (4/16) + port (2) | 7 box keys (7 × 32)
///          | Ed25519 signature (64) | ML-DSA-65 signature (3,309)
///          | AEAD tag (16)
///
/// salt     = 16 random bytes, drawn per call
/// tag      = first 16 B of SHA-256("cleona-distress-tag/v1" ‖ founding_ed25519_pk ‖ salt)
/// body_key = HKDF-SHA-256(founding_ed25519_pk, salt, "cleona-distress-body/v1")
/// ```
///
/// The holder entries are those of the card (`card_address.dart`: type 4 =
/// IPv4, 6 = IPv6, port little endian as there). A call is therefore 4,891
/// to 4,941 B — one byte above the 4,940 B the table of §13.4.2 sums to
/// (its rows add up to 4,941 with three IPv6 holders; finding in
/// `mycelium/berichte/S448-BAU-NOTRUF-P0-P2.md`).
///
/// ── THE SIGNATURES (§13.4.2, §13.4.5) ─────────────────────────────────────
///
/// Both — Ed25519 and ML-DSA-65 of the founding keys — over
/// `"cleona-distress-call/v1" ‖ network channel ‖ open part ‖ every sealed
/// field before the signatures`. The label is not sent; the network channel
/// is the wire literal of the build (`kNetworkChannel`, "cleona-beta" or
/// "cleona-live", both 11 B), so a call of one network never verifies in
/// the other. Hybrid because the answer carries the pair secret and is
/// sealed against the call's own key pair — only the signature binds that
/// key pair to the identity (§13.4.5).
///
/// A holder checks by form ([distressFormFault]); a contact with the
/// founding keys reads the whole call ([distressCallRead]). Whether it
/// answered a call before is the contact's memory (§13.4.4 item 1).
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/config/network_channel.dart' show kNetworkChannel;
import 'package:cleona/core/crypto/oqs_ffi.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/card_address.dart';

const int kDistressVersion = 1;
const int kDistressSaltBytes = 16;
const int kDistressTagBytes = 16;

/// The open part: version, issue minute, salt, tag (§13.4.6: 37 B).
const int kDistressOpenBytes = 1 + 4 + kDistressSaltBytes + kDistressTagBytes;

const int kDistressCodeBytes = 16;
const int kDistressBoxKeys = 7;
const int kDistressHoldersAtMost = 3;

/// 31 days from the issue minute (§13.4.6), not renewed.
const int kDistressLifetimeMinutes = 31 * 24 * 60;

/// A call at most this far ahead of the holder's clock (§13.4.2).
const int kDistressAheadMinutes = 10;

const int _x25519 = 32, _edSignature = 64, _aeadTag = 16, _boxKey = 32;

/// Sealed fields without the holder entries (the count byte included).
const int _sealedFixed = _x25519 +
    OqsFFI.mlKemPublicKeyLength +
    kDistressCodeBytes +
    1 +
    1 +
    kDistressBoxKeys * _boxKey +
    _edSignature +
    OqsFFI.mlDsaSignatureLength;

/// Everything but the holder entries.
const int _callFixed = kDistressOpenBytes + _sealedFixed + _aeadTag;

const int _ipv4Entry = 1 + 4 + 2;
const int _ipv6Entry = 1 + 16 + 2;

/// The smallest call: one IPv4 holder (4,891 B).
const int kDistressCallAtLeast = _callFixed + _ipv4Entry;

/// The largest call: three IPv6 holders (4,941 B).
const int kDistressCallAtMost =
    _callFixed + kDistressHoldersAtMost * _ipv6Entry;

final Uint8List _tagLabel = utf8.encode('cleona-distress-tag/v1');
final Uint8List _bodyLabel = utf8.encode('cleona-distress-body/v1');
final Uint8List _signLabel = utf8.encode('cleona-distress-call/v1');

/// UTC minutes since 1970-01-01 — the clock of the issue minute.
int distressMinuteOf(DateTime t) =>
    t.toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;

/// `first 16 B of SHA-256("cleona-distress-tag/v1" ‖ founding_ed25519_pk ‖ salt)`.
Uint8List distressTag(Uint8List foundingEd25519Pk, Uint8List salt) {
  _length('founding key', foundingEd25519Pk, 32);
  _length('salt', salt, kDistressSaltBytes);
  return Uint8List.fromList(SodiumFFI()
      .sha256((BytesBuilder(copy: false)
            ..add(_tagLabel)
            ..add(foundingEd25519Pk)
            ..add(salt))
          .toBytes())
      .sublist(0, kDistressTagBytes));
}

/// `HKDF-SHA-256(founding_ed25519_pk, salt, "cleona-distress-body/v1")`.
Uint8List distressBodyKey(Uint8List foundingEd25519Pk, Uint8List salt) {
  _length('founding key', foundingEd25519Pk, 32);
  _length('salt', salt, kDistressSaltBytes);
  return SodiumFFI().hkdfSha256(foundingEd25519Pk,
      salt: salt, info: _bodyLabel, length: 32);
}

/// The open part of a call, readable by every node.
class DistressOpen {
  final int version;
  final int issueMinute;
  final Uint8List salt;
  final Uint8List tag;

  DistressOpen._(this.version, this.issueMinute, this.salt, this.tag);

  /// The first [kDistressOpenBytes] of [call], or `null` if it is shorter.
  static DistressOpen? read(Uint8List call) {
    if (call.length < kDistressOpenBytes) return null;
    final minute = ByteData.sublistView(call, 1, 5).getUint32(0, Endian.big);
    return DistressOpen._(
        call[0],
        minute,
        Uint8List.fromList(call.sublist(5, 5 + kDistressSaltBytes)),
        Uint8List.fromList(
            call.sublist(5 + kDistressSaltBytes, kDistressOpenBytes)));
  }

  /// Whether [foundingEd25519Pk] forms this call's tag (§13.4.4: one hash
  /// per contact, nothing sent).
  bool matches(Uint8List foundingEd25519Pk) =>
      foundingEd25519Pk.length == 32 &&
      _same(distressTag(foundingEd25519Pk, salt), tag);
}

/// The sealed fields a call names (§13.4.2) — drawn for the call as for an
/// invitation (§15.2) and kept by the issuing device for the call's life.
class DistressBody {
  /// The call's own key pair (public halves): X25519 and ML-KEM-768.
  final Uint8List letterX25519Pk;
  final Uint8List letterMlKemPk;
  final Uint8List code;

  /// Difficulty of the proof of work a request must carry (§15.5.1).
  final int difficulty;

  /// The device's fixed neighbours at issue, 1 to 3 (§5.2).
  final List<CardAddress> holders;

  /// Seven Ed25519 public keys drawn at random (§13.4.3).
  final List<Uint8List> boxKeys;

  DistressBody({
    required Uint8List letterX25519Pk,
    required Uint8List letterMlKemPk,
    required Uint8List code,
    required this.difficulty,
    required List<CardAddress> holders,
    required List<Uint8List> boxKeys,
  })  : letterX25519Pk = Uint8List.fromList(letterX25519Pk),
        letterMlKemPk = Uint8List.fromList(letterMlKemPk),
        code = Uint8List.fromList(code),
        holders = List.unmodifiable(holders),
        boxKeys = List.unmodifiable([for (final k in boxKeys) Uint8List.fromList(k)]) {
    _length('letter key X25519', letterX25519Pk, _x25519);
    _length('letter key ML-KEM', letterMlKemPk, OqsFFI.mlKemPublicKeyLength);
    _length('code', code, kDistressCodeBytes);
    if (difficulty < 0 || difficulty > 0xFF) {
      throw ArgumentError('difficulty is one byte');
    }
    if (holders.isEmpty || holders.length > kDistressHoldersAtMost) {
      throw ArgumentError('1 to $kDistressHoldersAtMost holders, '
          'got ${holders.length}');
    }
    if (boxKeys.length != kDistressBoxKeys) {
      throw ArgumentError('$kDistressBoxKeys box keys, got ${boxKeys.length}');
    }
    for (final k in boxKeys) {
      _length('box key', k, _boxKey);
    }
  }

  /// The sealed fields before the signatures.
  Uint8List _fields() {
    final b = BytesBuilder(copy: false)
      ..add(letterX25519Pk)
      ..add(letterMlKemPk)
      ..add(code)
      ..addByte(difficulty)
      ..addByte(holders.length);
    for (final h in holders) {
      addressWrite(b, h);
    }
    for (final k in boxKeys) {
      b.add(k);
    }
    return b.toBytes();
  }
}

/// Builds and signs a call. The founding keys follow from the seed
/// (§13.1.1); [foundingEd25519Sk] is libsodium's 64 B form. [salt] only
/// for a test — otherwise drawn here.
Uint8List distressCallWrite({
  required DistressBody body,
  required Uint8List foundingEd25519Pk,
  required Uint8List foundingEd25519Sk,
  required Uint8List foundingMlDsaSk,
  required int issueMinute,
  Uint8List? salt,
  String? network,
}) {
  if (issueMinute < 0 || issueMinute > 0xFFFFFFFF) {
    throw ArgumentError('issue minute is four bytes');
  }
  final s = salt ?? SodiumFFI().randomBytes(kDistressSaltBytes);
  final open = Uint8List(kDistressOpenBytes)
    ..[0] = kDistressVersion
    ..setRange(5, 5 + kDistressSaltBytes, s)
    ..setRange(5 + kDistressSaltBytes, kDistressOpenBytes,
        distressTag(foundingEd25519Pk, s));
  ByteData.sublistView(open, 1, 5).setUint32(0, issueMinute, Endian.big);
  final fields = body._fields();
  final signed = _signedInput(network, open, fields);
  final ed = SodiumFFI().signEd25519(signed, foundingEd25519Sk);
  final dsa = (OqsFFI()..init()).mlDsaSign(signed, foundingMlDsaSk);
  if (dsa.length != OqsFFI.mlDsaSignatureLength) {
    throw StateError('ML-DSA-65 signature of ${dsa.length} B');
  }
  final sealed = SodiumFFI().aesGcmEncrypt(
      (BytesBuilder(copy: false)
            ..add(fields)
            ..add(ed)
            ..add(dsa))
          .toBytes(),
      distressBodyKey(foundingEd25519Pk, s),
      Uint8List(cryptoAeadAes256GcmNpubBytes));
  return (BytesBuilder(copy: false)
        ..add(open)
        ..add(sealed))
      .toBytes();
}

/// Whether a call of [length] B can carry 1 to 3 holder entries of 7 or
/// 19 B each — the only sizes the table of §13.4.2 allows.
bool distressSizeFits(int length) {
  final entries = length - _callFixed;
  for (var n = 1; n <= kDistressHoldersAtMost; n++) {
    for (var v6 = 0; v6 <= n; v6++) {
      if (n * _ipv4Entry + v6 * (_ipv6Entry - _ipv4Entry) == entries) {
        return true;
      }
    }
  }
  return false;
}

/// The holders' check by form (§13.4.2 "Checked by its holders by form"):
/// `null` if a holder keeps [call] at [nowMinute], otherwise the reason. The
/// proof of work of the deposit is the transport's (`durable_proof.dart`).
String? distressFormFault(Uint8List call, int nowMinute) {
  final o = DistressOpen.read(call);
  if (o == null) return 'shorter than the open part (${call.length} B)';
  if (o.version != kDistressVersion) return 'version ${o.version} unknown';
  if (!distressSizeFits(call.length)) return 'size ${call.length} B';
  if (o.issueMinute > nowMinute + kDistressAheadMinutes) {
    return 'issue minute ${o.issueMinute - nowMinute} min ahead';
  }
  if (nowMinute - o.issueMinute > kDistressLifetimeMinutes) {
    return 'older than 31 days';
  }
  return null;
}

/// What a contact read from a call: the [body] when every check holds,
/// otherwise [fault] says which one failed.
class DistressRead {
  final DistressOpen? open;
  final DistressBody? body;
  final String? fault;

  const DistressRead._(this.open, this.body, this.fault);

  bool get ok => body != null;

  @override
  String toString() => ok ? 'DistressRead(ok)' : 'DistressRead($fault)';
}

/// The contact's check (§13.4.4 item 1): form, tag, seal, fields and both
/// signatures against the founding keys it holds of that contact.
DistressRead distressCallRead(
  Uint8List call, {
  required Uint8List foundingEd25519Pk,
  required Uint8List foundingMlDsaPk,
  required int nowMinute,
  String? network,
}) {
  DistressRead fail(String why, [DistressOpen? o]) =>
      DistressRead._(o, null, why);
  final form = distressFormFault(call, nowMinute);
  if (form != null) return fail(form);
  final o = DistressOpen.read(call)!;
  if (!o.matches(foundingEd25519Pk)) return fail('tag does not match', o);
  Uint8List plain;
  try {
    plain = SodiumFFI().aesGcmDecrypt(
        Uint8List.fromList(call.sublist(kDistressOpenBytes)),
        distressBodyKey(foundingEd25519Pk, o.salt),
        Uint8List(cryptoAeadAes256GcmNpubBytes));
  } on Object {
    return fail('seal does not open', o);
  }
  var p = 0;
  Uint8List read(int n) {
    if (p + n > plain.length) throw const FormatException('short');
    final r = Uint8List.fromList(plain.sublist(p, p + n));
    p += n;
    return r;
  }

  DistressBody body;
  int fieldsEnd;
  try {
    final x = read(_x25519);
    final kem = read(OqsFFI.mlKemPublicKeyLength);
    final code = read(kDistressCodeBytes);
    final difficulty = read(1)[0];
    final count = read(1)[0];
    if (count < 1 || count > kDistressHoldersAtMost) {
      return fail('holder count $count', o);
    }
    final holders = [
      for (var i = 1; i <= count; i++) addressRead(read, 'holder $i'),
    ];
    final boxes = [for (var i = 0; i < kDistressBoxKeys; i++) read(_boxKey)];
    fieldsEnd = p;
    body = DistressBody(
        letterX25519Pk: x,
        letterMlKemPk: kem,
        code: code,
        difficulty: difficulty,
        holders: holders,
        boxKeys: boxes);
  } on Object catch (e) {
    return fail('fields unreadable: $e', o);
  }
  if (plain.length - fieldsEnd != _edSignature + OqsFFI.mlDsaSignatureLength) {
    return fail('signatures of ${plain.length - fieldsEnd} B', o);
  }
  final signed = _signedInput(
      network, call.sublist(0, kDistressOpenBytes), plain.sublist(0, fieldsEnd));
  final ed = plain.sublist(fieldsEnd, fieldsEnd + _edSignature);
  final dsa = plain.sublist(fieldsEnd + _edSignature);
  if (!SodiumFFI().verifyEd25519(signed, ed, foundingEd25519Pk)) {
    return fail('Ed25519 signature does not verify', o);
  }
  if (!(OqsFFI()..init()).mlDsaVerify(signed, dsa, foundingMlDsaPk)) {
    return fail('ML-DSA-65 signature does not verify', o);
  }
  return DistressRead._(o, body, null);
}

Uint8List _signedInput(String? network, Uint8List open, Uint8List fields) =>
    (BytesBuilder(copy: false)
          ..add(_signLabel)
          ..add(utf8.encode(network ?? kNetworkChannel))
          ..add(open)
          ..add(fields))
        .toBytes();

void _length(String what, Uint8List b, int n) {
  if (b.length != n) throw ArgumentError('$what must be $n B, got ${b.length}');
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
