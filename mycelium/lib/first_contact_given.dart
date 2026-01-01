/// What a first contact carries of an EXISTING pair: the pair secret a
/// distress answer hands back (§13.4.3, D-160, S448 Notruf P5) and the
/// renewal parts that go with it (§4.3 "hands `s_AB` and the renewal parts
/// back during a restore", §13.5.5, §15.5; D-161, S448 G-E). Moved out of
/// `first_contact_pair.dart` (line budget) and re-exported from there.
///
/// ── THE PARTS BLOCK ─────────────────────────────────────────────────────
///
/// Two parts, named by their role in the exchange: the invitation ISSUER's
/// and the REQUESTER's, each `number 1 B (0 = none) | part 32 B (only with
/// number > 0)`, at most 66 B:
///
///  * acceptance (3) of a re-contact — behind the neighbour list with count
///    bit 0x10: the issuer (the contact) hands back its own part and the
///    recovering requester's part as it holds it;
///  * request (2) answering a distress call — behind `s_AB`: the issuer is the
///    recovering identity (its part as the contact holds it), the requester
///    the contact (its own part in effect).
library;

import 'dart:typed_data';

import 'package:mycelium/card.dart' show Card;
import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/invitation.dart' show Invitation;
import 'package:mycelium/neighbour_list.dart' show PairPart, kRenewalPartLength;

/// The renewal parts that go back with `s_AB`: the invitation issuer's and
/// the requester's (see the library comment), `null` where a side has none.
typedef ReturnedParts = ({PairPart? issuer, PairPart? requester});

/// Per join: the parts its acceptance (3) carried (`first_contact.dart`).
final Expando<ReturnedParts> acceptanceParts = Expando('returned parts');

/// The pair secret the request (2) built for a [Card] carries — set by the
/// contact that answers a distress call (§13.4.4) on the card it forms from
/// the call; `requestBuild` reads it. On the card because `first_contact.dart`
/// stands at its line budget and the card is what [Join] hands on.
final Expando<Uint8List> requestPairSecret = Expando('request pair secret');

/// The renewal parts the same request carries behind `s_AB` (D-161) — set
/// with [requestPairSecret] where the contact holds any and recognized the
/// call's keys.
final Expando<ReturnedParts> requestParts = Expando('request parts');

/// The pair secrets the requests (2) on a distress record carried (§13.4.3),
/// by the record's invitation entry: requester ([givenKey]) → `s_AB`. Set when
/// a request arrives; the answer (3) returns the same value (§15.5). The
/// record holds the same map and the first-contact store saves it
/// (`invitation_box_values.dart`), so it survives a restart.
final Expando<Map<String, Uint8List>> givenSecrets = Expando('given secrets');

/// The renewal parts those requests carried, keyed as [givenSecrets] (D-161).
final Expando<Map<String, ReturnedParts>> givenParts = Expando('given parts');

/// The key of [who] in [givenSecrets]: its identifier in hex.
String givenKey(Address who) => who.identifier
    .map((x) => x.toRadixString(16).padLeft(2, '0'))
    .join();

/// A request (2) from [who] on the distress record [e] carried [secret] and
/// [parts]: both are kept for the answer (§13.4.3, §4.3).
void givenNote(Invitation e, Address who, Uint8List? secret,
    ReturnedParts? parts) {
  if (secret == null) return;
  (givenSecrets[e] ??= {})[givenKey(who)] = secret;
  if (parts != null) (givenParts[e] ??= {})[givenKey(who)] = parts;
}

/// Per identity (its [PostBox]): told the sender of every receipt (4) its
/// invitations get — on the inviting side the moment the pair stands, which
/// the restore request after a distress call waits for (§13.5.1).
final Expando<void Function(Address who)> receiptHeard =
    Expando('receipt heard');

/// Writes the parts block (library comment).
void partsWrite(BytesBuilder b, ReturnedParts parts) {
  for (final p in [parts.issuer, parts.requester]) {
    b.addByte(p?.number ?? 0);
    if (p != null) b.add(p.value);
  }
}

/// Reads the parts block with [read] (which throws on missing bytes).
ReturnedParts partsRead(Uint8List Function(int n) read) {
  PairPart? part() {
    final number = read(1)[0];
    return number == 0
        ? null
        : (number: number, value: Uint8List.fromList(read(kRenewalPartLength)));
  }

  return (issuer: part(), requester: part());
}

/// The length of the parts block [parts] writes.
int partsLength(ReturnedParts parts) =>
    2 + (parts.issuer == null ? 0 : 32) + (parts.requester == null ? 0 : 32);
