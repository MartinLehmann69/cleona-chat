/// The WebRTC doors behind an invitation line — the suffix `.w` (D-176 (2):
/// "a letter behind the invitation line"; build plan
/// `berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md` 1.3 (3), 1.5).
///
/// ── WHERE IT STANDS ───────────────────────────────────────────────────────
///
/// ```
/// cleona:N:<card ‖ crc>.<key suffix 46>[.s[.p]][.a<…>][.d<…>].w<base64url(doors ‖ crc16)>
/// ```
/// BEHIND `.d`, never in front of it: the `.d` reader of 4.2.11
/// (`card_door.dart`) allows only `.s`, `.p` and `.a` in front of its letter
/// and ends with `(?![A-Za-z0-9_-])`, so a following `.` leaves its match
/// whole. 4.2.8, 4.2.9 and 4.2.10 end their line, key, `.s` and `.p`
/// patterns before a further full stop (`smoke_webrtc_door_entry.dart`
/// checks it against the patterns of the tags). QR code and NFC carry the
/// packed card alone and stay unchanged.
///
/// ── CONTENT ───────────────────────────────────────────────────────────────
///
/// The list of `webrtc_door_entry.dart`, then a CRC-16 over the packed card
/// and the list (little endian) — it binds the suffix to exactly this
/// invitation. A damaged or foreign suffix leaves the card without WebRTC
/// doors, never without the card. At most 202 + 2 = 204 B, 272 characters.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mycelium/card.dart';
import 'package:mycelium/webrtc_door_entry.dart';

/// The letter of the suffix.
const String kWebrtcDoorMark = '.w';

final Expando<List<WebrtcDoorEntry>> _doors = Expando('line shows .w');

final _suffix = RegExp(r'^(?:\.s)?(?:\.p)?(?:\.a[A-Za-z0-9_-]+)?'
    r'(?:\.d[A-Za-z0-9_-]+)?\.w([A-Za-z0-9_-]+)(?![A-Za-z0-9_-])');

/// The WebRTC doors the line [k] came from (or goes into) names.
List<WebrtcDoorEntry> cardWebrtcDoors(Card k) => _doors[k] ?? const [];

/// [k] naming [doors] behind its line (at most [kWebrtcDoorsAtMost]); the
/// card's bytes stay the same.
Card cardShowingWebrtcDoors(Card k, List<WebrtcDoorEntry> doors) {
  _doors[k] = doors.isEmpty
      ? null
      : List.unmodifiable(doors.take(kWebrtcDoorsAtMost));
  return k;
}

/// The suffix for [k] — `''` when it names no WebRTC door.
String webrtcDoorSuffix(Card k, int Function(Uint8List) crc) {
  final doors = cardWebrtcDoors(k);
  if (doors.isEmpty) return '';
  final body = webrtcDoorsBytes(doors);
  final c = crc(Uint8List.fromList([...k.pack(), ...body]));
  final text = base64Url
      .encode([...body, c & 0xFF, (c >> 8) & 0xFF]).replaceAll('=', '');
  return '$kWebrtcDoorMark$text';
}

/// [card] naming the WebRTC doors of the suffix that stands in [rest]
/// (behind the key suffix, `.s`, `.p`, `.a` and `.d`), when its checksum
/// fits this card; otherwise [card] unchanged.
Card webrtcDoorRead(String rest, Card card, int Function(Uint8List) crc) {
  final m = _suffix.firstMatch(rest);
  if (m == null) return card;
  final Uint8List raw;
  try {
    raw = base64Url.decode(base64Url.normalize(m.group(1)!));
  } on FormatException {
    return card;
  }
  if (raw.length < 3) return card;
  final body = Uint8List.sublistView(raw, 0, raw.length - 2);
  final got = raw[raw.length - 2] | (raw[raw.length - 1] << 8);
  if (crc(Uint8List.fromList([...card.pack(), ...body])) != got) return card;
  final doors = webrtcDoorsFrom(Uint8List.fromList(body));
  return doors == null ? card : cardShowingWebrtcDoors(card, doors);
}
