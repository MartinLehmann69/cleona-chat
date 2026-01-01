/// The pair state at the mailbox (proposal M, part M1 — S391, §4.3, §8.1,
/// §8.2 of the proposal; owner approval 17.09.2026, D1 = a, D2 = a).
///
/// Here stands what the mailbox KNOWS about its pairs and to whom it
/// SAYS something about it:
///
///  * [MailboxPair.inboundCodes] — under which codes packets for this
///    identity come (registered with the fixed neighbour, part M2);
///  * [MailboxPair.pairFrom], [MailboxPair.dayPkFrom] — what a sender
///    needs for a contact;
///  * [MailboxPair.dayKeyDistribute] — the own public
///    day keys to the contacts, only at edges and at most every
///    14 days per contact (no clock, working rule 5); a first contact needs
///    none — its request (2) and acceptance (3) carry them (proposal E);
///  * a contact's fixed neighbours, as they ride sealed in its messages and
///    acknowledgements (§9.2, proposal "contacts as fixed neighbours" rule 5
///    — the former notice `0x17` sent to every contact at a change is gone
///    without replacement): `neighbour_stamp.dart` (F10, with the stamp);
///  * [MailboxPair.whereAreYouContent], [MailboxPair.whereAreYouAccept] — the
///    fixed neighbours once more, when NO route carries any more: as the
///    content of a `0x23` (§8.1), sealed symmetrically under `K_AB`.
///
/// Each of them also serves the GROUP PAIRS (§4.3, D-36,
/// `mailbox_group_pair.dart`): a co-member who is not a contact has a
/// `K_AB`, codes and day keys, never a route or a fixed seat.
///
/// The day key notice is an ordinary sealed message with its own kind
/// (`kinds.dart`), receipted like any, without a history entry.
/// The `0x23` content is NOT: no message at all (§8.1), see [suchContentSeal].
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/first_contact_pair.dart';
import 'package:mycelium/invitation.dart' as inv show kGracePeriodSeconds;
import 'package:mycelium/memory.dart' show Reader;
import 'package:mycelium/mailbox_crossing.dart';
import 'package:mycelium/mailbox_group_pair.dart';
import 'package:mycelium/mailbox_inbound.dart' show MailboxInbound;
import 'package:mycelium/mailbox_pair_contact.dart';
import 'package:mycelium/mailbox_pair_renewal.dart';
import 'package:mycelium/mailbox_pair_renewal_restore.dart';
import 'package:mycelium/mailbox_recovery_pairs.dart';
import 'package:mycelium/card_address.dart';
import 'package:mycelium/message.dart' show Inbound;
import 'package:mycelium/neighbour_keys.dart' show NeighbourKeysContact;
import 'package:mycelium/neighbour_list.dart';
import 'package:mycelium/neighbour_stamp.dart' show NeighbourStampContact;
import 'package:mycelium/neighbourhood_card.dart';
import 'package:mycelium/pair.dart';
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/node_first_contact_box.dart';
import 'package:mycelium/host_contact_seats.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/envelope.dart';
import 'package:mycelium/where_are_you_answer.dart';
import 'package:mycelium/day_key_notice.dart';

/// No new shipment of the day keys to the same contact before this interval.
const Duration kDayKeyInterval = Duration(days: 14);

extension MailboxPair on Mailbox {
  /// Connects the first contact of this identity with the mailbox
  /// (`first_contact_pair.dart`). Once when creating the mailbox.
  void pairHookSet() {
    pairHook[identity.postBox] = PairHook(
      knownRandom: pairRandomRecognized, // §15.5: not to a differing bundle
      heldParts: pairPartsHeld, // D-161: the renewal parts go back with s_AB
      // EDGE (§8.1): with `s_AB` the code contact→me arises — reported at once.
      // Proposal E: the requester's day keys are kept (the acceptance goes into
      // the post box under them), the own ones go in the acceptance: no message.
      onPair: (who, s, neighbour, dayKeys) {
        node.answerOut(who); // §8.2: the acceptance follows
        pairStartsAnew(who, s); // §13.5.5: another s_AB, no renewal parts
        pairBecomesContact(who); // §9.3: sent again with the receipt (4)
        contactRemember(who,
            pairRandom: s,
            neighbours: neighbour == null ? null : [neighbour],
            dayKey: dayKeys,
            dayKeySent: DateTime.now());
        crossingNote(who, s); // §15.5: given while the own request is open
        node.codeRoute.codesChanged();
      },
      crossingMark: crossingMark, // §15.5, D-154
      crossingReceipt: crossingReceipt,
      crossingWaits: (who) => crossingWaits(who) || pairContactDue(who),
      onContactStands: (who) {
        node.answerSettled(who);
        host.contactSeatsEdge(); // §5.2: the new contact may take a seat
        node.codeRoute.codesChanged(); // EDGE (§8.1), receipt (4)
        pairContactStands(who); // §9.3, D-221: a former group pair, once
      },
      namedNeighbours: () => ownNeighbours, // §9.2, in the acceptance
      boxSend: (packet, value, named) =>
          unawaited(node.depositNamed(packet, value, named, way: BoxWay.foreign(named: named), meeting: node.meetingPoints)),
      // In the clear to a stranger's neighbour: never a contact (6.5).
      // §15.5: the address that answered the registration (F-B).
      ownNeighbour: () => switch (cardSeatForStrangers(node.neighbourhood)) {
            final n? => node.codeRoute.registration.namedAddress(n),
            null => null,
          },
      underCodeSend: (code, neighbour, packet, {firstContact = false}) {
        final f = underCodeSend;
        f == null
            ? report?.call('under code: no route connected (M2) — '
                '${packet.length} B not sent')
            : f(code, neighbour, packet, firstContact: firstContact);
      },
    );
  }

  /// All codes under which packets for this identity come on UTC day [day]:
  /// per contact with `s_AB` code(contact→me, day), per invitation
  /// whose acceptance window is open, its first-contact code (even
  /// used up — a recontact comes under the same one), per open
  /// join its one-time answer code.
  List<Uint8List> inboundCodes(int day, {int? nowSeconds}) {
    final me = identity.postBox;
    final now =
        nowSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return [
      // Contacts AND group pairs (§4.3, D-36): both form a `K_AB`.
      for (final k in pairPartners)
        pairCode(pairKey(k.address, k.s),
            fromPk: foundingPk(k.address),
            toPk: foundingPk(me.address),
            day: day),
      ...pairPreviousInboundCodes(day), // §4.3 (D-161): the switch, codes only
      ...recoveryInboundCodes(day), // §13.2.1, D-70: restored, not anchored
      ...crossingInboundCodes(day), // §15.5: the other value, until the switch ends
      for (final e in identity.invitations.all)
        if (!e.revoke &&
            now <= e.expiryUnixSeconds + inv.kGracePeriodSeconds)
          firstContactCode(e.code),
      for (final b in identity.joins)
        if (!b.done && !b.declined) b.answerCode,
    ];
  }

  /// `K_AB` the codes hang on and fixed neighbours of a contact, or `null` without `s_AB`.
  /// Step 3 names each of them in its one `0x22` (§8.1, `code_send.dart`). While the own
  /// renewal part is not shown, the previous pair secret's (§4.3; tags: [pairCurrent]).
  ({Uint8List kAB, List<CardAddress> neighbours, Uint8List foundingPk})?
      pairFrom(Address contact) {
    final id = identifierFrom(contact);
    final k = contactOrNull(id);
    // A contact keeps its own `s_AB`; a group pair has the inviter's (§4.3).
    final p = k == null ? groupPairOrNull(id) : null;
    final address = k?.address ?? p?.address;
    final s = k?.pairRandom ?? p?.pairRandom;
    if (address == null || s == null || address.foundingEd25519Pk == null) return null;
    return (
      kAB: pairCodeKey(id) ?? pairKey(address, s),
      neighbours: k?.neighbours ?? p!.neighbours,
      foundingPk: foundingPk(address),
    );
  }

  /// The fixed neighbours this identity names to its contacts (D3):
  /// `host_contact_seats.dart`, [HostContactSeats.namedTo]; for the list in a
  /// message or acknowledgement as the reader [to] can use them (§9.2, D-92 B).
  List<CardAddress> get ownNeighbours => host.namedTo(this, node.neighbourhood.fixedNeighbours);
  List<CardAddress> ownNeighboursFor(Address to) =>
      host.namedTo(this, node.neighbourhood.fixedNeighbours, to: to);

  /// The sealed content of a `0x23` to [contact] ("where are you", §8.1):
  /// the own fixed neighbours ([ownNeighbours]), sealed with [suchContentSeal] —
  /// BUILT, not sent.
  ///
  /// It is not sent via the ladder, but by the forwarder
  /// under the pair code, because no route carries any more — that is the occasion
  /// of the search. The recipient takes it in [whereAreYouAccept]
  /// and afterwards knows the neighbour via which it can answer.
  ///
  /// `null` if this mailbox does not know the contact (then there is
  /// no `K_AB`) or if there is no fixed neighbour — then the
  /// search has nothing to communicate, and `node_codes.dart` leaves out the `0x23`.
  Uint8List? whereAreYouContent(Address contact) {
    final kAB = pairCurrent(contact); // §4.3: the previous pair secret makes codes only
    final n = ownNeighbours;
    if (kAB == null || n.isEmpty) return null;
    final stamp = namedStamp(contact, n); // F10, E-3 3a: the same rule
    return suchContentSeal(kAB, n,
        keys: readsKeysOf(contact), // S407
        stamp: readsStampsOf(contact) ? stamp : null);
  }

  /// Opposite direction to [whereAreYouContent]: a `0x23` content has arrived here
  /// under [code] (§8.1). Which contact of THIS mailbox sends under
  /// this code — and does its seal open? Then its fixed neighbours stand
  /// in it; they are remembered, answered and returned, else `null`.
  ///
  /// The packet names no identifier, only the code (proposal M) — the
  /// assignment therefore runs via the code, not via a sender.
  /// The computation covers yesterday/today/tomorrow, as `isOwnCode`
  /// does: two clocks never stand at the same second, and a `0x23`
  /// travels over two hops.
  ///
  /// The effort is one X25519 per contact. That is acceptable because only
  /// what [CodeRoute.isOwnCode] has already affirmed arrives here: only a contact
  /// can form an own code.
  List<CardAddress>? whereAreYouAccept(Uint8List code, Uint8List content,
      {DateTime? now}) {
    final me = identity.postBox;
    final today = utcDay(now ?? DateTime.now());
    for (final k in pairPartners) {
      final kAB = pairKey(k.address, k.s);
      for (var day = today - 1; day <= today + 1; day++) {
        final c = pairCode(kAB,
            fromPk: foundingPk(k.address),
            toPk: foundingPk(me.address),
            day: day);
        if (!_equal(c, code)) continue;
        final o = suchContentOpen(kAB, content), n = o?.list;
        if (n == null) {
          report?.call('0x23 from ${identifierFrom(k.address).substring(0, 8)}: '
              'seal does not open — discarded');
          return null;
        }
        contactOrNull(identifierFrom(k.address)) == null
            ? groupPairNeighbours(k.address, n) // never makes a contact
            : whereAreYouHeard(k.address, o!); // S407 bit, F10 stamp
        whereAreYouAnswer(k.address); // §8.1: the recipient answers (W-1)
        return n;
      }
    }
    return recoveryWhereAreYou(code, content, today); // §13.2.1, D-70
  }

  /// The public day key of a contact for the day, or `null`.
  Uint8List? dayPkFrom(Address contact, int day) =>
      (contactOrNull(identifierFrom(contact))?.dayKey ??
          groupPairOrNull(identifierFrom(contact))?.dayKey)?[day];

  /// Edge "start", "network change" or "new contact": gives every contact
  /// (with [only]: only this one) the own day keys of the next
  /// [kDayKeyDays] days — only if it has none yet or the
  /// last shipment lies at least [kDayKeyInterval] back.
  /// Returns the number of shipments.
  int dayKeyDistribute({Address? only, DateTime? now}) {
    final at = now ?? DateTime.now();
    final due = [
      for (final k in contacts)
        if ((only == null || k.address.sameIdentity(only)) &&
            (k.dayKeySent == null ||
                at.difference(k.dayKeySent!) >=
                    kDayKeyInterval))
          k,
    ];
    // §8.2: "each contact and each group pair" (`mailbox_group_pair.dart`).
    final pairs = groupPairsDue(only: only, at: at);
    if (due.isEmpty && pairs.isEmpty) return 0;
    final today = utcDay(at);
    final content = dayKeyBuild({
      for (var t = today; t < today + kDayKeyDays; t++)
        t: deriveDayKey(identity.postBox, t).pk,
    });
    for (final k in due) {
      dayKeyNoticeSend(k.address, content, routeTo(k)); // W-2b: counted later
    }
    for (final p in pairs) {
      dayKeyNoticeSend(p.address, content, null);
    }
    return due.length + pairs.length;
  }

  /// A pair notice has arrived ([Inbound.kind]). Only from a
  /// KNOWN contact; no history entry, no callback upwards.
  void pairNoticeAccept(Inbound e, {DateTime? now}) {
    final k = contactOrNull(identifierFrom(e.from));
    final today = utcDay(now ?? DateTime.now());
    try {
      if (k == null && groupPairNoticeAccept(e, today)) return;
    } on Object catch (f) {
      report?.call('Pair notice discarded: $f');
      return;
    }
    if (k == null) {
      report?.call('Pair notice from unknown identifier — discarded');
      return;
    }
    try {
      switch (e.kind) {
        // D-161 (§8.2): from a contact with the bit only under a signature.
        case kinds.kDayKey when keysPassedOver(e):
          report?.call('day keys under the tag alone — passed over (§4.4.3)');
        case kinds.kDayKey:
          contactRemember(k.address,
              dayKey: dayKeysMerge(k.dayKey, dayKeyRead(e.content), today));
        default:
          report?.call('pair notice of unknown kind ${e.kind} — discarded');
      }
    } on Object catch (f) {
      report?.call('Pair notice discarded: $f');
    }
  }
}

/// The content of a `0x23` ("where are you", §8.1): `nonce 24 ‖
/// AEAD(fixed neighbours)` — the list of `neighbour_list.dart`, count 1..3
/// + addresses: **48 B for one IPv4, 98 B for three IPv6**, against
/// `kSuchContentAtMost` = 1140 B (`node_codes.dart`). XSalsa20-
/// Poly1305 under [suchSealKey], as `group.dart` demonstrates it for `K_C`.
///
/// ── WHY SYMMETRIC, AND WHY WITHOUT A SIGNATURE ──────────────────────
///
/// §8.1 says "one part, **no message inside**". An ordinary
/// message does not even fit in here: the hybrid envelope (§4)
/// costs a FIXED overhead of 7736 B — measured on 22.09.2026 for
/// plaintexts of 4 to 40 B. Even without the inner signature it would stay
/// above the limit, solely because of the ML-KEM-768 ciphertext (1088 B).
///
/// **AUTHENTICITY** therefore does not come from a signature, but
/// from the fact that only two devices have `K_AB`. That is the same assumption
/// on which the pair code already rests (`pair.dart`): whoever can form the code of one
/// direction IS the contact. Poly1305 carries it here — whoever
/// does not have the key does not get the seal open and cannot
/// forge it either. A signature on top says nothing
/// additional and costs 3309 B.
///
/// **NAMED EXCEPTION to §4.6** (owner decision 22.09.2026):
/// per-message forward secrecy deliberately does NOT apply here. `K_AB` is
/// long-lived, so a recorded `0x23` can be opened later. But whoever
/// breaks `K_AB` can anyway compute all pair codes of this pair for
/// every day and thereby assign both sides to each other at the fixed neighbour
/// — the neighbour address adds nothing to that which they would not
/// already have. The exception stands here at the code; the owner enters it into the architecture document
/// himself.
Uint8List suchContentSeal(Uint8List kAB, List<CardAddress> neighbours,
    {bool keys = false, int? stamp}) {
  final clear = BytesBuilder();
  neighbourListWrite(clear, neighbourListClean(neighbours),
      least: 1, withKeys: keys, stamp: stamp);
  final na = SodiumFFI();
  final nonce = na.randomBytes(cryptoSecretBoxNonceBytes);
  return (BytesBuilder()
        ..add(nonce)
        ..add(na.secretBoxEncrypt(
            clear.toBytes(), suchSealKey(kAB), nonce)))
      .toBytes();
}

/// Counterpart to [suchContentSeal]. `null` if the seal does not open under
/// [kAB] or if behind it there is not EXACTLY one list of 1..3 —
/// a foreign key, a twisted byte and an appended remainder
/// all fall through the same door.
({List<CardAddress> list, bool keyed, int? stamp})? suchContentOpen(
    Uint8List kAB, Uint8List content) {
  if (content.length <= cryptoSecretBoxNonceBytes) return null;
  try {
    final clear = SodiumFFI().secretBoxDecrypt(
        Uint8List.sublistView(content, cryptoSecretBoxNonceBytes),
        suchSealKey(kAB),
        Uint8List.sublistView(content, 0, cryptoSecretBoxNonceBytes));
    final l = Reader(clear);
    final a = neighbourListReadStamped(l.bytes, 'neighbours of the search',
        least: 1, withKeys: true, withStamp: true);
    l.done();
    return a;
  } on Object {
    return null;
  }
}

bool _equal(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Payload of the day keys: count (1 B), per day u32 + 32 B.
Uint8List dayKeyBuild(Map<int, Uint8List> days) {
  final b = BytesBuilder()..addByte(days.length);
  for (final e in days.entries) {
    b.add((ByteData(4)..setUint32(0, e.key, Endian.big)).buffer.asUint8List());
    b.add(e.value);
  }
  return b.toBytes();
}

/// Counterpart to [dayKeyBuild]; throws on every form error.
Map<int, Uint8List> dayKeyRead(Uint8List content) {
  final l = Reader(content);
  final n = l.byte();
  if (n == 0 || n > kDayKeyDays) {
    throw FormatException('$n day keys, allowed 1..$kDayKeyDays');
  }
  final out = <int, Uint8List>{};
  for (var i = 0; i < n; i++) {
    final t = l.u32();
    if (out.containsKey(t)) throw FormatException('Day $t duplicated');
    out[t] = l.bytes(32);
  }
  l.done();
  return out;
}
