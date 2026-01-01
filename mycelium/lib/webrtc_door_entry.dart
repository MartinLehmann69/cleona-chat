/// A WebRTC door entry — where a WebRTC door listens on UDP, the fingerprint
/// of its DTLS certificate and the key a caller proves to it (D-176 (2);
/// S461 E-20 "g-8 b g-9 a g-10 c", E-24 "g-14 b, g-13 a"; build plan
/// `berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md` 1.3, 1.5).
///
/// ── LAYOUT ──────────────────────────────────────────────────────────────────
///
/// ```
/// count (1 B, 1–3)
/// per entry: type (1) + address (4/16) + port (2)  — the card's codec
///            | certificate fingerprint (32 B, SHA-256 over the DER)
///            | door key (16 B)
/// ```
///
/// 55 B per IPv4 entry, 67 B per IPv6 entry, at most 1 + 3 × 67 = 202 B.
///
/// ── WHY A LIST OF ITS OWN ─────────────────────────────────────────────────
///
/// A 4.2.11 reader of the door list (`door_entry.dart`, `doorsFrom`) throws
/// on anything it does not know and discards the WHOLE list — a WebRTC entry
/// inside `.d`, `0x07` or a private door (218) would take the TLS doors with
/// it (D-176 (2): "its entries travel on a way of their own"). So these
/// entries travel only behind `.w` (`card_webrtc_door.dart`), in cover as
/// content `0x08` (`cover_stream_content.dart`) and, for a private door, as
/// message type 219 to a contact that showed capability bit 1024.
///
/// The port is the door's own UDP port, drawn once and kept, never the data
/// port (G-14 b): the data port stays 1,200-B uniform.
library;

import 'dart:typed_data';

import 'package:mycelium/card.dart'
    show CardAddress, CardFormatError, addressRead, addressWrite;
import 'package:mycelium/door_entry.dart' show kDoorKeyLength, kDoorsAtMost;

/// The length of a certificate fingerprint (SHA-256).
const int kWebrtcFingerprintLength = 32;

/// At most this many WebRTC doors in one line or cover packet, and a caller
/// knocks at up to this many WebRTC doors at once — three per kind (G-9 a).
const int kWebrtcDoorsAtMost = kDoorsAtMost;

class WebrtcDoorEntry {
  /// Where the door listens — type, address and its own UDP port.
  final CardAddress address;

  /// SHA-256 over the DER of the door's DTLS certificate.
  final Uint8List fingerprint;

  /// The door key ([kDoorKeyLength] B).
  final Uint8List key;

  WebrtcDoorEntry(this.address, Uint8List fingerprint, Uint8List key)
      : fingerprint = Uint8List.fromList(fingerprint),
        key = Uint8List.fromList(key) {
    if (fingerprint.length != kWebrtcFingerprintLength) {
      throw ArgumentError('fingerprint must be $kWebrtcFingerprintLength '
          'bytes, was ${fingerprint.length}');
    }
    if (key.length != kDoorKeyLength) {
      throw ArgumentError('door key must be $kDoorKeyLength bytes, '
          'was ${key.length}');
    }
  }

  /// Same address and port (fingerprint and key not compared).
  bool sameAddress(WebrtcDoorEntry o) => address.equal(o.address);

  /// Same address, fingerprint and key.
  bool same(WebrtcDoorEntry o) =>
      sameAddress(o) &&
      webrtcSameBytes(fingerprint, o.fingerprint) &&
      webrtcSameBytes(key, o.key);

  @override
  String toString() => 'WebRTC door $address';
}

/// Writes [l] (1 to [kWebrtcDoorsAtMost] entries) — a longer list is a
/// programming error of the caller.
void webrtcDoorsWrite(BytesBuilder b, List<WebrtcDoorEntry> l) {
  if (l.isEmpty || l.length > kWebrtcDoorsAtMost) {
    throw ArgumentError('${l.length} WebRTC doors, 1 to $kWebrtcDoorsAtMost');
  }
  b.addByte(l.length);
  for (final e in l) {
    addressWrite(b, e.address);
    b
      ..add(e.fingerprint)
      ..add(e.key);
  }
}

/// Reads what [webrtcDoorsWrite] wrote; throws [CardFormatError] on
/// anything else.
List<WebrtcDoorEntry> webrtcDoorsRead(Uint8List Function(int length) read) {
  final n = read(1)[0];
  if (n == 0 || n > kWebrtcDoorsAtMost) {
    throw CardFormatError('WebRTC door count $n, 1 to $kWebrtcDoorsAtMost');
  }
  return [
    for (var i = 0; i < n; i++)
      WebrtcDoorEntry(
          addressRead(read, 'WebRTC door ${i + 1}'),
          Uint8List.fromList(read(kWebrtcFingerprintLength)),
          Uint8List.fromList(read(kDoorKeyLength))),
  ];
}

/// [webrtcDoorsWrite] as bytes.
Uint8List webrtcDoorsBytes(List<WebrtcDoorEntry> l) {
  final b = BytesBuilder();
  webrtcDoorsWrite(b, l);
  return b.toBytes();
}

/// [webrtcDoorsRead] over the whole of [raw]; `null` when it is not exactly
/// such a list. Never throws — what comes from outside is nothing to fail on.
List<WebrtcDoorEntry>? webrtcDoorsFrom(Uint8List raw) {
  var i = 0;
  Uint8List read(int n) {
    if (i + n > raw.length) throw CardFormatError('WebRTC door list too short');
    return Uint8List.sublistView(raw, i, i += n);
  }

  try {
    final l = webrtcDoorsRead(read);
    return i == raw.length ? l : null;
  } on Object {
    return null;
  }
}

/// A print of [l] that changes when an address, a fingerprint or a key
/// changes — `''` for none.
String webrtcDoorsPrint(List<WebrtcDoorEntry> l) {
  if (l.isEmpty) return '';
  final b = StringBuffer();
  for (final x in webrtcDoorsBytes(l)) {
    b.write(x.toRadixString(16).padLeft(2, '0'));
  }
  return b.toString();
}

/// The WebRTC doors for `.w` and `0x08`: the [own] entries first — none
/// while the door is [private] —, then the [known] ones, one per address,
/// at most [kWebrtcDoorsAtMost]. Private doors received never stand here.
List<WebrtcDoorEntry> webrtcDoorsForLine(
    List<WebrtcDoorEntry> own, List<WebrtcDoorEntry> known,
    {required bool private}) {
  final out = <WebrtcDoorEntry>[if (!private) ...own.take(kWebrtcDoorsAtMost)];
  for (final d in known) {
    if (out.length >= kWebrtcDoorsAtMost) break;
    if (!out.any((o) => o.sameAddress(d))) out.add(d);
  }
  return out;
}

/// The order a caller knocks in: private doors first, then the [known]
/// ones, one per address (§11.6a "Who knocks", newest first).
List<WebrtcDoorEntry> webrtcDoorsKnockOrder(
    List<WebrtcDoorEntry> private, List<WebrtcDoorEntry> known) {
  final out = <WebrtcDoorEntry>[];
  for (final d in [...private, ...known]) {
    if (!out.any((o) => o.sameAddress(d))) out.add(d);
  }
  return out;
}

/// Constant-time comparison of two byte strings of the same length.
bool webrtcSameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}
