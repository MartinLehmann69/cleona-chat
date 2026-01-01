/// The card neighbour's record key in the TEXT form of an invitation (V4.2
/// §11.9, §15.6; S407 a', owner decisions 09.10.2026: "Zu 1 = Ja", mixed
/// operation "B").
///
/// The card itself stays as 4.2.3 reads it (version `0x02`): its reader
/// (`Card.unpack`) rejects any other version, any neighbour flag but 0/1 and
/// every surplus byte, so the key cannot travel inside it. It travels BEHIND
/// the line instead:
///
/// ```
/// cleona:1:<card ‖ crc>.<base64url(record key 32 ‖ crc16(card ‖ key) 2)>
/// ```
///
/// The suffix stands behind every line this build issues: an all-zero key
/// says "no key known", and the suffix itself says the issuer reads keyed
/// neighbour lists ([Card.readsKeys]) — so the requester's first message
/// can carry its keyed list, and the issuer learns the same of it
/// (`neighbour_keys.dart`).
///
/// A 4.2.3 reader finds the line with `cleona:([12]):([A-Za-z0-9_-]+)` —
/// the match ends at the `.` — and never sees the suffix (`398a6e40`
/// `card_text.dart`, `outInvitationLine`, first match). This reader takes the
/// suffix only when its checksum binds it to exactly this card; a stray
/// full stop or a damaged suffix leaves the card without a key, never
/// without the card. QR and NFC carry the packed card in binary; a 4.2.3
/// reader rejects any byte more there, so they carry no key.
///
/// F10 (§9.2, §15.6; S440 E-3 1a): a second full stop and the letter `s`
/// behind the 46 characters say the issuer reads list stamps
/// ([Card.readsStamps]). 4.2.8 and 4.2.9 match the key with the same pattern
/// as below (`card_text_key.dart:40` in `bfedf270a` and `ea993eeb2`): after
/// the 46 characters it only demands no further base64url character — the
/// `.` is none — and nothing reads the rest of the line. This reader takes
/// `.s` only behind a suffix whose checksum fits; the checksum cannot cover
/// it, or 4.2.9 would refuse the key.
///
/// U-0 P7 (§4.6 "Within 4.2", §15.6): a further `.p` behind `.s` says the
/// issuer reads one-time prekeys — only on the line of an identity that shows
/// that capability ([cardShowingPrekeys]); the same reasoning as for `.s`
/// lets 4.2.8 and 4.2.9 take the key from a line ending in `.s.p`.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:mycelium/card.dart';
import 'package:mycelium/card_door.dart';
import 'package:mycelium/card_stable.dart';
import 'package:mycelium/card_webrtc_door.dart';

/// Length of a record key (§11.9: the x-only secp256k1 key, BIP-340).
const int kRecordKeyLength = 32;

/// 32 B key + 2 B checksum, base64url without padding.
const int _suffixChars = 46;

final _suffix = RegExp(r'^\.([A-Za-z0-9_-]{46})(?![A-Za-z0-9_-])');

/// Behind the key suffix: the issuer reads list stamps (F10).
const String kReadsStampsMark = '.s';
final _stampsMark = RegExp(r'^\.s(?![A-Za-z0-9_-])');

/// Behind [kReadsStampsMark]: the issuer reads one-time prekeys (U-0 P7).
const String kReadsPrekeysMark = '.p';
final _prekeysMark = RegExp(r'^\.s\.p(?![A-Za-z0-9_-])');
final Expando<bool> _readsPrekeys = Expando('line shows .p');

/// Whether the line [k] came from (or goes into) shows `.p`.
bool cardReadsPrekeys(Card k) => _readsPrekeys[k] ?? false;

/// [k], its line showing `.p` exactly when [shows] (§15.6); the card's bytes
/// stay the same — QR and NFC carry no mark.
Card cardShowingPrekeys(Card k, bool shows) {
  _readsPrekeys[k] = shows ? true : null;
  return k;
}

/// [line] with the suffix: the card neighbour's record key, or 32 zero bytes,
/// then [kReadsStampsMark] — this build reads list stamps — and
/// [kReadsPrekeysMark] where [cardReadsPrekeys].
///
/// [read] (S452 N-3): [k] is a card this device READ and hands on to its own
/// join. `.s` then stands only where the issuer showed it ([Card.readsStamps];
/// §8.1 "the second suffix of its invitation line", §9.2, §15.6, D-141):
/// writing the own `.s` there made a 4.2.8/4.2.9 card (no `.s`), and a QR or
/// NFC card (no marks), a stamp reader, and that release dropped every list
/// stamped for it. The key suffix stays as 4.2.8 and 4.2.9 hand it on: every
/// release of the range reads keyed lists, and without it a QR or NFC contact
/// between two current devices never gets the tagged envelope (§4.4.3).
String withNeighbourKey(String line, Card k, int Function(Uint8List) crc,
    {bool read = false}) {
  final key = k.neighbourAddress?.recordKey ?? Uint8List(kRecordKeyLength);
  final c = crc(Uint8List.fromList([...k.pack(), ...key]));
  final body = base64Url
      .encode([...key, c & 0xFF, (c >> 8) & 0xFF]).replaceAll('=', '');
  assert(body.length == _suffixChars);
  // S457 stage 1: the stable nodes `.a` behind everything 4.2.8–4.2.10 read
  // (`card_stable.dart`) — the issuer's own, or a read card's as it showed them;
  // S457 A: the doors `.d` behind `.a` (`card_door.dart`), the same way;
  // S461: the WebRTC doors `.w` behind `.d` (`card_webrtc_door.dart`).
  final a =
      stableSuffix(k, crc) + doorSuffix(k, crc) + webrtcDoorSuffix(k, crc);
  if (read && !k.readsStamps) return '$line.$body$a';
  final p = cardReadsPrekeys(k) ? kReadsPrekeysMark : '';
  return '$line.$body$kReadsStampsMark$p$a';
}

/// [card] flagged [Card.readsKeys] and with the record key that stands right
/// after [end] in [purged], when the suffix is there and its checksum fits
/// this card — and flagged [Card.readsStamps] when `.s` follows the suffix;
/// otherwise [card] unchanged.
Card neighbourKeyRead(
    String purged, int end, Card card, int Function(Uint8List) crc) {
  final n = card.neighbourAddress;
  if (end > purged.length) return card;
  final m = _suffix.firstMatch(purged.substring(end));
  if (m == null) return card;
  final Uint8List raw;
  try {
    raw = base64Url.decode('${m.group(1)!}==');
  } on FormatException {
    return card;
  }
  final key = Uint8List.sublistView(raw, 0, kRecordKeyLength);
  final got = raw[kRecordKeyLength] | (raw[kRecordKeyLength + 1] << 8);
  if (crc(Uint8List.fromList([...card.pack(), ...key])) != got) return card;
  final none = key.every((b) => b == 0);
  final rest = purged.substring(end + m.end);
  return webrtcDoorRead(
      rest,
      doorRead(
          rest,
          stableRead(
              rest,
              cardShowingPrekeys(
                  cardWithNeighbour(
                      card, none || n == null ? n : n.withRecordKey(key),
                      readsKeys: true,
                      readsStamps: _stampsMark.hasMatch(rest)),
                  _prekeysMark.hasMatch(rest)),
              crc),
          crc),
      crc);
}

/// [c] naming [neighbour] instead of its own — the same invitation, and the
/// same `.p` ([cardReadsPrekeys]), `.a` ([cardStableNodes]), `.d`
/// ([cardDoors]) and `.w` ([cardWebrtcDoors]).
Card cardWithNeighbour(Card c, CardAddress? neighbour,
        {bool? readsKeys, bool? readsStamps}) =>
    cardShowingWebrtcDoors(cardShowingDoors(cardShowingStable(cardShowingPrekeys(Card(
      channel: c.channel,
      letterKeyX25519: c.letterKeyX25519,
      fingerprint: c.fingerprint,
      ownAddresses: c.ownAddresses,
      neighbourAddress: neighbour,
      publisherKey: c.publisherKey,
      relay: c.relay,
      difficulty: c.difficulty,
      code: c.code,
      expiryUnixSeconds: c.expiryUnixSeconds,
      readsKeys: readsKeys ?? c.readsKeys,
      readsStamps: readsStamps ?? c.readsStamps,
    ), cardReadsPrekeys(c)), cardStableNodes(c)), cardDoors(c)),
        cardWebrtcDoors(c));
