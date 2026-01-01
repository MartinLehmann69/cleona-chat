/// The doors behind an invitation line — the suffix `.d` (S457 E-17 A-F4 b:
/// door entries travel only in the invitation and in cover; draft
/// `berichte/S457-VORLAGE-443-VOLL.md` part A §3 "Einladung").
///
/// ── WHERE IT STANDS ───────────────────────────────────────────────────────
///
/// ```
/// cleona:N:<card ‖ crc>.<key suffix 46>[.s[.p]][.a<…>].d<base64url(doors ‖ crc16)>
/// ```
/// Behind everything the 4.2.8, 4.2.9 and 4.2.10 readers look at, exactly as
/// `.a` (`card_stable.dart`): their line pattern ends at the first `.`, their
/// key pattern demands no further base64url character behind its 46, and
/// 4.2.10's `.s` and `.s.p` patterns demand the same behind the letter. The
/// stable-node reader of this build stops at the `.` in front of `d`. QR code
/// and NFC carry the packed card alone and stay unchanged.
///
/// ── CONTENT ───────────────────────────────────────────────────────────────
///
/// The door list of `door_entry.dart` (count 1–3, then per door type +
/// address + port + key), then a CRC-16 over the packed card and the list
/// (little endian) — it binds the suffix to exactly this invitation. A
/// damaged or foreign suffix leaves the card without doors, never without the
/// card. At most 106 + 2 = 108 B, 144 characters.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mycelium/card.dart';
import 'package:mycelium/door_entry.dart';

/// The letter of the suffix.
const String kDoorMark = '.d';

final Expando<List<DoorEntry>> _doors = Expando('line shows .d');

final _suffix = RegExp(
    r'^(?:\.s)?(?:\.p)?(?:\.a[A-Za-z0-9_-]+)?\.d([A-Za-z0-9_-]+)(?![A-Za-z0-9_-])');

/// The doors the line [k] came from (or goes into) names.
List<DoorEntry> cardDoors(Card k) => _doors[k] ?? const [];

/// [k] naming [doors] behind its line (at most [kDoorsAtMost]); the card's
/// bytes stay the same.
Card cardShowingDoors(Card k, List<DoorEntry> doors) {
  _doors[k] =
      doors.isEmpty ? null : List.unmodifiable(doors.take(kDoorsAtMost));
  return k;
}

/// The suffix for [k] — `''` when it names no door.
String doorSuffix(Card k, int Function(Uint8List) crc) {
  final doors = cardDoors(k);
  if (doors.isEmpty) return '';
  final body = doorsBytes(doors);
  final c = crc(Uint8List.fromList([...k.pack(), ...body]));
  final text = base64Url
      .encode([...body, c & 0xFF, (c >> 8) & 0xFF]).replaceAll('=', '');
  return '$kDoorMark$text';
}

/// [card] naming the doors of the suffix that stands in [rest] (behind the
/// key suffix, `.s`, `.p` and `.a`), when its checksum fits this card;
/// otherwise [card] unchanged.
Card doorRead(String rest, Card card, int Function(Uint8List) crc) {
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
  final doors = doorsFrom(Uint8List.fromList(body));
  return doors == null ? card : cardShowingDoors(card, doors);
}
