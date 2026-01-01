/// What first contact additionally carries since proposal M (S391, §4.3,
/// §8.1, §15.2 of the proposal; owner approval 17.09.2026, D2 = a).
///
/// ── THE TWO PAYLOADS ─────────────────────────────────────────────────
///
/// ```
/// Request (2), in the seal:     code | answer code 16 B | neighbour (flag + address)
///                               | 31 day keys × 32 B | introduction (optional)
///   answering a distress call:  … | introduction (always, empty fields too)
///                               | s_AB 32 B   (§13.4.3, §15.5)
/// Acceptance (3), in the seal:  0x01 | s_AB 32 B | 31 day keys × 32 B
///                               | fixed neighbours (count + ≤ 3 addresses, §9.2)
///                               | renewal parts (only with count bit 0x10:
///                                 issuer, requester — number 1 B + part 32 B,
///                                 number 0 = none; a re-contact, D-161)
///                               | introduction (optional)
/// Rejection (3):                0x00
/// ```
///
/// **Day keys** (proposal E, owner approval 28.09.2026): the sender's 31
/// public day keys (§8.2) — they are the edge "new contact", so a first
/// contact needs no day-key message of its own. The first of them belongs to
/// the UTC day of the request's time window (visible in its header, §15.5.1)
/// on BOTH packets: the answer names no time, and the requester knows its own
/// request. Without them the post box would be circular — the answer to a
/// request collected from a post box has no other way to its sender.
///
/// The **answer code** is a one-time code of the joiner: it registers it
/// with its fixed neighbour, and the acceptance comes there under it.
/// The **neighbour** is the fixed neighbour of the joiner — the inviter
/// has no card from it and learns it only here. **`s_AB`** is created by the
/// ACCEPTING side; an acceptance without it is no contact (`pair.dart`).
///
/// The proposal says "back in the bundle". The bundle (1) goes out
/// before the inviter knows who is asking, and is therefore not sealed
/// — only the acceptance (3) goes back sealed. It is the place.
///
/// ── WHY AN EXPANDO ─────────────────────────────────────────────────
///
/// [Join] and [Invitation] arise in the node (`node_join.dart`,
/// `node_invitation.dart`), but the pair data belongs to the mailbox.
/// [pairHook] hangs the connection on the identity's [PostBox] —
/// the same object that both carry as `me` —, without the node having to
/// pass it through.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/memory_invitation.dart' show Reader, MemoryError;
import 'package:mycelium/card_address.dart';
import 'package:mycelium/neighbour_list.dart';
import 'package:mycelium/pair.dart'
    show kCodeLength, kPairRandomLength, kDayKeyDays, deriveDayKey;
import 'package:mycelium/envelope.dart';
import 'package:mycelium/introduction.dart';
import 'package:mycelium/first_contact_given.dart';

export 'package:mycelium/first_contact_given.dart';

/// Sends [packet] under [code] to the neighbour [neighbour] (step 3 of
/// proposal M — built in part M2); [firstContact]: also to it at once (§8.1).
typedef CodeSend = void Function(
    Uint8List code, CardAddress neighbour, Uint8List packet, {bool firstContact});

/// The connection from first contact to the mailbox of an identity.
class PairHook {
  /// `s_AB` of an already existing contact — a recontact gets
  /// the same, otherwise the codes of both sides would not match. `null`
  /// also for a request whose key bundle differs from the held one (§15.5
  /// "Re-contact", §13.5.5): it never receives the pair secret held.
  final Uint8List? Function(Address who) knownRandom;

  /// The renewal parts held for [who] that go back with `s_AB` on a
  /// re-contact (§4.3, §15.5) — `null` where [knownRandom] gives none.
  final ReturnedParts? Function(Address who)? heldParts;

  /// The accepting side has accepted [who]: `s_AB`, its neighbour and the
  /// day keys its request carried (proposal E).
  final void Function(Address who, Uint8List sAB, CardAddress? neighbour,
      Map<int, Uint8List> dayKeys) onPair;

  /// The receipt (4) from [who] is there — the edge "new contact" on the
  /// inviting side.
  final void Function(Address who) onContactStands;

  /// The own fixed neighbour, or `null`.
  final CardAddress? Function() ownNeighbour;

  /// The route under a code.
  final CodeSend underCodeSend;

  /// The fixed neighbours this identity names to a contact (§9.2) — they
  /// ride in the acceptance (3). Without it: none.
  final List<CardAddress> Function()? namedNeighbours;

  /// Leaves [packet] in the post box under [value], with the holders [named]
  /// first (§8.2) — for an answer to a request collected from a post box
  /// that has no contact behind it (the rejection, proposal E).
  final void Function(Uint8List packet, Uint8List value, List<CardAddress> named)?
      boxSend;

  /// §15.5 "Simultaneous mutual requests": the doubling mark for the own
  /// receipt (4) when the answer to the own request carries [sAB] and this
  /// side gave [who] a different one while that request was open; else `null`.
  final Uint8List? Function(Address who, Uint8List sAB)? crossingMark;

  /// A receipt (4) from [who] arrived with [content] (§15.5): the mark it may
  /// carry, and that [who] has completed its own request.
  final void Function(Address who, Uint8List content)? crossingReceipt;

  /// Whether a receipt from [who] is still awaited for a doubling (§15.5), or
  /// by the open messages of a former group pair (§9.3) — also after a
  /// restart, when no invitation in memory has accepted [who].
  final bool Function(Address who)? crossingWaits;

  PairHook({
    required this.knownRandom,
    this.heldParts,
    required this.onPair,
    required this.onContactStands,
    required this.ownNeighbour,
    required this.underCodeSend,
    this.namedNeighbours,
    this.boxSend,
    this.crossingMark,
    this.crossingReceipt,
    this.crossingWaits,
  });
}

/// Length of the doubling mark in the receipt (4), §15.5.
const int kCrossingMarkLength = 16;

/// The doubling mark of the two values [s1] and [s2] (§15.5):
/// `first 16 B SHA-256("cleona-crossing/v1" ‖ min ‖ max)`, bytewise order.
Uint8List crossingMarkOf(Uint8List s1, Uint8List s2) {
  final first = bytesBefore(s1, s2);
  return Uint8List.fromList(SodiumFFI()
      .sha256(Uint8List.fromList([
        ...'cleona-crossing/v1'.codeUnits,
        ...(first ? s1 : s2),
        ...(first ? s2 : s1),
      ]))
      .sublist(0, kCrossingMarkLength));
}

/// Whether [a] comes before (or equals) [b] in bytewise order.
bool bytesBefore(Uint8List a, Uint8List b) {
  for (var i = 0; i < a.length && i < b.length; i++) {
    if (a[i] != b[i]) return a[i] < b[i];
  }
  return a.length <= b.length;
}

/// The payload of the receipt (4): `0x01`, followed by [mark] where the side
/// saw a doubling (§15.5). A 4.2.8/4.2.9 reader looks at no content.
Uint8List receiptContentBuild(Uint8List? mark) =>
    Uint8List.fromList([1, ...?mark]);

/// The doubling mark a receipt payload carries, or `null` (none, or a form
/// this reader does not know).
Uint8List? receiptMarkRead(Uint8List content) =>
    content.length == 1 + kCrossingMarkLength && content[0] == 1
        ? Uint8List.sublistView(content, 1)
        : null;

/// Per identity (its [PostBox]) the hook of its mailbox.
final Expando<PairHook> pairHook = Expando('pairHook');

/// The request payload after the code. [pairSecret]: only in a request that
/// answers a distress call (§13.4.3, §15.5 "pair secret").
typedef RequestExtra = ({
  Uint8List answerCode,
  CardAddress? neighbour,
  Map<int, Uint8List> dayKeys,
  Introduction? self,
  Uint8List? pairSecret,
  ReturnedParts? parts, // D-161: behind s_AB (`first_contact_given.dart`)
});

/// Length of the day keys in (2) and (3): [kDayKeyDays] × 32 B.
const int kDayKeysLength = kDayKeyDays * 32;

/// The public day keys of [me] from UTC day [fromDay] on, [kDayKeyDays] of them.
Uint8List dayKeysBuild(PostBox me, int fromDay) {
  final b = BytesBuilder();
  for (var d = fromDay; d < fromDay + kDayKeyDays; d++) {
    b.add(deriveDayKey(me, d).pk);
  }
  return b.toBytes();
}

/// Builds the payload of the request (2); [dayKeys] from [dayKeysBuild].
/// Without [pairSecret] the bytes are those of every earlier 4.2 version.
Uint8List requestContentBuild(Uint8List code, Uint8List answerCode,
    CardAddress? neighbour, Uint8List dayKeys, Introduction? self,
    {Uint8List? pairSecret, ReturnedParts? parts}) {
  if (answerCode.length != kCodeLength || dayKeys.length != kDayKeysLength) {
    throw ArgumentError('Answer code must have $kCodeLength B, day keys '
        '$kDayKeysLength B');
  }
  final b = BytesBuilder()
    ..add(code)
    ..add(answerCode);
  optionalAddressWrite(b, neighbour);
  b.add(dayKeys);
  if (pairSecret == null) return introductionAppend(b.toBytes(), self);
  if (pairSecret.length != kPairRandomLength) {
    throw ArgumentError('pair secret must have $kPairRandomLength B');
  }
  // The introduction stands whole, so that the reader finds where it ends.
  b
    ..add((self ?? Introduction()).pack())
    ..add(pairSecret);
  if (parts != null) partsWrite(b, parts); // D-161 (§4.3, §13.5)
  final out = b.toBytes();
  if (out.length > kPayloadAtMostBytes) {
    throw IntroductionError('Payload has ${out.length} B, at most '
        '$kPayloadAtMostBytes B');
  }
  return out;
}

/// Where the introduction from [at] ends, by its two length fields — or
/// `null` if they do not fit into [c].
int? _introductionEnd(Uint8List c, int at) {
  var p = at;
  for (var i = 0; i < 2; i++) {
    if (p + 2 > c.length) return null;
    p += 2 + (c[p] | (c[p + 1] << 8));
  }
  return p <= c.length ? p : null;
}

Map<int, Uint8List> _dayKeysRead(Uint8List Function(int n) read, int fromDay) =>
    {for (var d = fromDay; d < fromDay + kDayKeyDays; d++) d: read(32)};

/// Reads what stands behind the code of the request. Throws
/// [IntroductionError] on every form error — the request is then
/// rejected like one with a greeting that is too long.
/// [fromDay] is the UTC day of the request's time window (header).
RequestExtra requestExtraRead(Uint8List content, int from, int fromDay) {
  final l = Reader(Uint8List.sublistView(content, from));
  var consumed = 0;
  Uint8List read(int n) {
    consumed += n;
    return l.bytes(n);
  }

  try {
    final answerCode = read(kCodeLength);
    final neighbour = optionalAddressRead(read, 'neighbour of the request');
    final dayKeys = _dayKeysRead(read, fromDay);
    final at = from + consumed;
    // A distress answer (§13.4.3): the whole introduction, then exactly the
    // 32 B of s_AB, and (D-161) the parts block. Every other payload is read
    // exactly as before.
    final end = _introductionEnd(content, at);
    final rest = end == null ? -1 : content.length - end - kPairRandomLength;
    final parts = rest <= 0 ? null : _partsExactly(content, end! + kPairRandomLength);
    if (content.length <= kPayloadAtMostBytes && (rest == 0 || parts != null)) {
      final self = introductionRead(Uint8List.sublistView(content, 0, end), at);
      return (
        answerCode: answerCode,
        neighbour: neighbour,
        dayKeys: dayKeys,
        self: self == null || self.empty ? null : self,
        pairSecret: Uint8List.fromList(
            content.sublist(end!, end + kPairRandomLength)),
        parts: parts,
      );
    }
    return (
      answerCode: answerCode,
      neighbour: neighbour,
      dayKeys: dayKeys,
      self: introductionRead(content, at),
      pairSecret: null,
      parts: null,
    );
  } on MemoryError catch (e) {
    throw IntroductionError(
        'Request without answer code/neighbour/day keys: ${e.reason}');
  } on CardFormatError catch (e) {
    throw IntroductionError('neighbour of the request: $e');
  }
}

/// The parts block behind `s_AB` of a distress answer, read exactly to the
/// end of [c] from [at] — or `null` (no block, or one that does not fit).
ReturnedParts? _partsExactly(Uint8List c, int at) {
  final l = Reader(Uint8List.sublistView(c, at));
  try {
    final p = partsRead(l.bytes);
    return at + partsLength(p) == c.length ? p : null;
  } on MemoryError {
    return null;
  }
}

/// Builds the payload of an acceptance (3). [parts] (a re-contact of a pair
/// that renewed, D-161): behind the neighbour list with bit 0x10 of its
/// count byte, per side the number (1 B, 0 = none) and the part (32 B);
/// without parts the payload is byte for byte that of 4.2.8/4.2.9.
Uint8List acceptanceContentBuild(Uint8List sAB, Uint8List dayKeys,
    List<CardAddress> neighbours, Introduction? self,
    [ReturnedParts? parts]) {
  if (sAB.length != kPairRandomLength || dayKeys.length != kDayKeysLength) {
    throw ArgumentError('s_AB must have $kPairRandomLength B, day keys '
        '$kDayKeysLength B');
  }
  final b = BytesBuilder()
    ..addByte(1)
    ..add(sAB)
    ..add(dayKeys);
  final withParts =
      parts != null && (parts.issuer != null || parts.requester != null);
  final l = BytesBuilder();
  neighbourListWrite(l, neighbourListClean(neighbours));
  final list = l.toBytes();
  if (withParts) list[0] |= kPartFollows;
  b.add(list);
  if (withParts) partsWrite(b, parts);
  return introductionAppend(b.toBytes(), self);
}

/// An acceptance (3) as read.
typedef Acceptance = ({
  Uint8List sAB,
  Map<int, Uint8List> dayKeys,
  List<CardAddress> neighbours,
  Introduction? self,
  ReturnedParts? parts,
});

/// Reads an acceptance (3); [fromDay] as for [requestExtraRead]. Throws
/// [IntroductionError] if `s_AB` or the day keys are missing — an acceptance
/// without them is none (proposal M, D2 = a; proposal E).
Acceptance acceptanceContentRead(Uint8List content, int fromDay) {
  if (content.isEmpty || content[0] != 1) {
    throw IntroductionError('no acceptance');
  }
  final l = Reader(Uint8List.sublistView(content, 1));
  var consumed = 1;
  Uint8List read(int n) {
    consumed += n;
    return l.bytes(n);
  }

  try {
    final sAB = read(kPairRandomLength);
    final dayKeys = _dayKeysRead(read, fromDay);
    // D-161: bit 0x10 of the count byte — the renewal parts follow the list.
    var withParts = false;
    var first = true;
    Uint8List masked(int n) {
      final b = read(n);
      if (!first) return b;
      first = false;
      withParts = b[0] & kPartFollows != 0;
      return Uint8List.fromList([b[0] & ~kPartFollows, ...b.skip(1)]);
    }

    final neighbours = neighbourListRead(
        masked, 'neighbours of the acceptance', withKeys: true);
    final parts = withParts ? partsRead(read) : null;
    return (
      sAB: sAB,
      dayKeys: dayKeys,
      neighbours: neighbours,
      self: introductionRead(content, consumed),
      parts: parts,
    );
  } on MemoryError catch (e) {
    throw IntroductionError('Acceptance without pair secret/day keys: '
        '${e.reason}');
  } on CardFormatError catch (e) {
    throw IntroductionError('neighbours of the acceptance: $e');
  }
}
