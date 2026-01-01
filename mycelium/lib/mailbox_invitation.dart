import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/bundle.dart' show lineBundleAddress;
import 'package:mycelium/first_contact_pair.dart' show acceptanceParts;
import 'package:mycelium/mailbox_invitation_card.dart';
import 'package:mycelium/mailbox_distress_return.dart' show distressGivenParts;
import 'package:mycelium/mailbox_pair_renewal_restore.dart';
import 'package:mycelium/first_contact.dart'
    show Join, ContactRequest, Introduction;
import 'package:mycelium/proof_of_work.dart' show ProofOfWork;
import 'package:mycelium/publisher_lookup.dart' show cardFromPublisher;
import 'package:mycelium/memory.dart' show Contact;
import 'package:mycelium/card.dart';
import 'package:mycelium/card_text_key.dart' show cardReadsPrekeys;
import 'package:mycelium/card_stable.dart' show cardStableNodes;
import 'package:mycelium/card_door.dart' show cardDoors;
import 'package:mycelium/card_webrtc_door.dart' show cardWebrtcDoors;
import 'package:mycelium/host_door.dart' show HostDoor;
import 'package:mycelium/host_door_webrtc.dart' show HostWebrtcDoor;
import 'package:mycelium/host_stable.dart' show HostStable;
import 'package:mycelium/node_outside.dart';
import 'package:mycelium/node_join.dart';
import 'package:mycelium/node_join_plea.dart';
import 'package:mycelium/node_invitation.dart';
import 'package:mycelium/node_helpers.dart' show outTheSegment;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_outbound.dart';
import 'package:mycelium/mailbox_crossing.dart';
import 'package:mycelium/mailbox_pair_contact.dart';
import 'package:mycelium/mailbox_first_contact.dart';
import 'package:mycelium/invitation_way_in.dart' show MailboxWayIn;
import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/host_contact_seats.dart' show HostContactSeats;
import 'package:mycelium/trace_first_contact.dart' show traceCardIssued, traceCardRead;

// The contacts that come back after a distress call (§13.4.3): line budget.
export 'package:mycelium/mailbox_distress_return.dart';

/// How a contact comes about: issue an invitation, join
/// one, decide a request — always AS the identity of this
/// mailbox.
///
/// A separate file for the same reason as `mailbox_amendment.dart` — the
/// line budget of `mailbox.dart` knows no exception. The cut is
/// the same as one level lower between `node.dart` and
/// `node_invitation.dart`: here stands how a counterpart COMES IN,
/// over there how it is used afterwards.
///
/// It gets by with the public side of [Mailbox]:
/// [Mailbox.node], [Mailbox.identity], [Mailbox.contactRemember],
/// [Mailbox.contactOrNull], [Mailbox.waitFor] and
/// [MailboxOutbound.giveUpAgain].
extension MailboxInvitation on Mailbox {
  /// Issues an invitation and returns card (QR) and invitation text
  /// (copy/paste) — the `cleona:2:` line with `pk_inv` and the key bundle
  /// (proposal E), so that a requester reaches this identity while it is off. [inPerson]: the card is being handed over
  /// face to face right now (NFC, QR on site) — a request
  /// on it is accepted without a second question (§15.5).
  /// [days]/[unlimited] choose the validity (§15.3), [label] the
  /// label for attributing incoming requests (§15.3
  /// "Attribution"). All three only at the issuer — of these the card carries
  /// only the expiry.
  ({Card card, String text}) invitationIssue({
    bool open = false,
    bool inPerson = false,
    int? days,
    bool unlimited = false,
    String label = '',
  }) {
    final (card, e) = node.invite(
        open: open,
        inPerson: inPerson,
        days: days,
        unlimited: unlimited,
        label: label,
        forField: identity);
    invitationsRemember(); // with the invitation's secret keys (R-b)
    traceCardIssued(this, card); // S405 (proposal D): field by field, and why
    // T-a: signed by the identity's Ed25519 key, checked at redemption;
    // §15.6: the chain from the fingerprint to the bundle's keys.
    return (card: card, text: invitationLine(card, e));
  }

  /// Revokes the invitation with [code] (§15.3): from now on a request
  /// on it is silently rejected, waiting ones are no question any more, and the
  /// revocation is saved — it survives the restart. `false` if no
  /// non-revoked invitation of this identity carries the code.
  bool invitationRevoke(Uint8List code) {
    final e = identity.invitations.toCode(code);
    if (e == null || e.revoke) return false;
    e.withdraw();
    invitationsRemember();
    return true;
  }

  /// §15.3 "Bulk revocation": revokes every not yet revoked
  /// invitation of this identity and saves. Returns their number.
  int allInvitationsRevoke() {
    final n = identity.invitations.allWithdraw();
    invitationsRemember();
    return n;
  }

  /// The contact requests waiting for the user's decision
  /// (§12.5, §15.4), the oldest first. At most 20 per invitation and
  /// 100 on the node; beyond that the oldest falls.
  List<ContactRequest> get contactRequests =>
      node.contactRequestsFor(identity);

  /// The ONE decision about a waiting request — [who] is the
  /// identifier of the requester ([identifierFrom]). Accept: answer (3) with the
  /// own introduction, the requester becomes a contact, its route remembered.
  /// Decline: answer with `0x00`, no contact (§15.5). `false` if no request
  /// from [who] is waiting or the invitation has been consumed in the meantime.
  /// [recontact]: the caller already keeps [who] as an accepted
  /// contact with the same keys (§15.5 re-contact) — the answer goes
  /// out without consuming the invitation (ES-11), even if it has been
  /// consumed in the meantime.
  bool contactRequestDecide(String who,
      {required bool accept, bool recontact = false, Introduction? self}) {
    for (final a in contactRequests) {
      if (identifierFrom(a.who) == who) {
        // S394-11: the own introduction goes into the answer (3), so the
        // requester holds the name at once instead of a placeholder.
        if (self != null) a.invitation.introduction = self;
        final given = accept ? distressGivenParts(a) : null; // D-161, §13.4.3
        final decided = a.invitation
            .decide(a, accept: accept, recontact: recontact);
        if (decided && given != null) pairPartsGiven(a.who, given);
        // Since S389 the buffer stands inside the invitation (§15.4, E-1) —
        // so the DECISION must be saved too. Without that a
        // declined request would stand there as a question again after the next start;
        // for an acceptance `requestAccepted` already saves, but
        // the rejection has no such path.
        if (decided) invitationsRemember();
        return decided;
      }
    }
    return false;
  }

  /// Joins via a pasted invitation text.
  ///
  /// Two steps, two time scales. Step 1 — fetch bundle, send request —
  /// is a round trip in the network: 5 s, otherwise [MailboxError]. With a
  /// `cleona:2:` line the bundle stands in the line: step 1 is the request
  /// alone, it goes out at once and waits for nothing (proposal E). Step 2 —
  /// the answer — comes when the inviter has DECIDED (§12.5), and that
  /// can take hours; there is no deadline for it. The future ends with
  /// the contact, or with [MailboxError] if declined. The
  /// contact is remembered even if nobody is waiting for the future any more.
  ///
  /// A card of the FOREIGN network channel immediately throws [CardChannelError], before
  /// any packet (§15.2).
  ///
  /// [onSent] reports the end of step 1: the bundle is checked,
  /// the request is out, [Address] is the counterpart. Whoever wants to display "request
  /// sent" hooks in HERE and not on the future —
  /// that only ends with the decision (S388). [introduction] stands in the
  /// request so that the inviter knows who is asking (§15.5).
  ///
  /// The out-of-band line (S405 F-1, owner decision 06.10.2026; §15.1
  /// "Neither side has to be on at the same time", §9.1, §12.2): no round
  /// trip, no deadline. [onSent] fires when a way carried the request or the
  /// post box took it (`in transit`); [onResting] when its placing ended
  /// without either — it is saved and goes out again at the next edge, no
  /// error. The join is saved as soon as the request exists. QR/NFC keep the
  /// round trip and its deadline (S405 V4).
  Future<Contact> join(String text,
      {Introduction? introduction,
      void Function(Address counterpart)? onSent,
      void Function(Address counterpart)? onResting}) async {
    final line = invitationCardRead(text); // `mailbox_invitation_card.dart`
    final card = line.card;
    // The relay list of the read card is remembered (§11.9 "learned from
    // the relay lists of cards it has read") — it has been read here, no matter
    // how the join turns out.
    host.relayRemember(card.relay);
    host.stableRemember(cardStableNodes(card)); // S457 stage 1: `.a`, source 3
    HostDoor.of(host)?.remember(cardDoors(card)); // S457 A: `.d`, kept for an edge
    HostWebrtcDoor.of(host)?.remember(cardWebrtcDoors(card)); // S461: `.w` likewise
    // ALL addresses of the card become neighbours (§11.8 source 3: "the
    // addresses and relays carried in the card") — IMMEDIATELY, not only after
    // a successful join: precisely whoever does not reach the inviter directly
    // (cellular) needs the others. Until S388 only the
    // neighbour address; but the inviter is itself a node that
    // holds post boxes. Only IPv4 is remembered (like the neighbourhood),
    // the own address never (`neighbourAdd`). Remembered here also means
    // restart-proof: every new neighbour is saved immediately (source 1).
    // S390: three fixed roles became the neighbour address plus the
    // issuer's address list (§15.2). EVERYTHING is entered that
    // `Neighbourhood.possible` lets through. A private address of a FOREIGN
    // segment it does not (S405 V6, `own_segment.dart`): from here it is
    // unreachable, §15.2 "a fact about you".
    for (final a in [card.neighbourAddress, ...card.ownAddresses]) {
      // S390: here stood `a.typ == KarteAdressTyp.ipv4`. A card with
      // IPv6 addresses is per §15.2 a completely ordinary card ("an
      // IPv6 LAN address next to an IPv4 public address is an ordinary
      // card, not a special case") — from it ZERO neighbours were entered until then,
      // without a message. What is unfit is rejected by
      // `Neighbourhood.possible`, and with a reason.
      if (a != null) host.neighbourRemember(a.address, a.port);
    }
    final result = Completer<Contact>();
    // A rejection that nobody is waiting for any more is not a crash.
    result.future.ignore();
    final bundle = line.bundle;
    traceCardRead(this, card, line: bundle != null); // S405 (proposal D)
    final issuer = bundle == null
        ? null
        : lineBundleAddress(bundle, card.letterKeyX25519,
            chain: line.chain, fingerprint: card.fingerprint);
    late final Join joining;
    joining = node.join(card,
        forField: identity,
        introduction: introduction,
        lineBundle: issuer,
        pkInv: line.pkInv,
        // Told one turn later: without a fixed neighbour the request leaves
        // INSIDE `node.join`, before `joining` is assigned.
        onRequest: issuer == null
            ? null
            : (inTransit) => scheduleMicrotask(() {
                  joinRemember(joining, pkInv: line.pkInv);
                  (inTransit ? onSent : onResting)?.call(issuer);
                }),
        onPlaced: () => scheduleMicrotask(() => joinRemember(joining, pkInv: line.pkInv)))
      ..onCompletion = (b) => unawaited(joinComplete(b, card, result));
    if (issuer != null) {
      // The request exists once the join has started — after the reply
      // code's registration was answered or failed (§15.5, F-B, §11.3a): an
      // event of the transport, no deadline here (S407-STILLE F-3). From
      // here the join survives a restart; nothing ends it but the answer (3).
      await node.joinStartedEvent(joining);
      joinRemember(joining, pkInv: line.pkInv);
      return result.future;
    }
    var current = joining;
    var counterpart = await _roundTrip(current);
    if (counterpart == null) {
      // §15.2 (E-3, S406): neither the card's addresses nor its neighbour
      // answered — ONE lookup under its publisher key, if it carries one, and
      // ONE more round trip to what the record names (`publisher_lookup.dart`).
      final moved = await cardFromPublisher(this, card);
      if (moved != null) {
        current = node.join(moved, forField: identity, introduction: introduction)
          ..onCompletion = (b) => unawaited(joinComplete(b, moved, result));
        counterpart = await _roundTrip(current);
      }
    }
    if (counterpart == null) {
      throw MailboxError('Join did not come about '
          '(no bundle from the other side)');
    }
    // §11.3a: the request (2) is answered (the issuer holds it) or failed.
    // Failed, the issuer is off and the QR/NFC join ends (§15.1, S405 V4) —
    // until S408 it waited for the answer (3) without end (FLAKERCA O-1).
    if (!await node.joinRequestOutcome(current)) {
      node.joinAbandon(current,
          forField: identity, why: 'the issuer did not take the request (§11.3a)');
      throw MailboxError('Join did not come about '
          '(the issuer did not take the request)');
    }
    joinsSupersede(current, result); // §15.4: the issuer answers only this one (S459 INVR-2)
    // Proposal E: the request is out — the join survives a restart until
    // the answer (3) comes (`mailbox_first_contact.dart`). Answered already
    // (the answer can overtake a lost end mark): nothing to restore.
    if (current.done || current.declined) return result.future;
    joinRemember(current);
    onSent?.call(counterpart);
    return result.future;
  }

  /// The QR/NFC round trip of [b]: its counterpart once the bundle came, or
  /// `null` once the transport says its plea failed — and then [b] has ended
  /// entirely (S405 V4). No deadline here (§11.3a, S407-STILLE F-3): the
  /// plea is a request the transport repeats and gives up
  /// (`node_join_plea.dart`); until S407 this waited 5 s plus the longest
  /// step-3 hand-on plus the registration of the reply code.
  Future<Address?> _roundTrip(Join b) async {
    final answered = await node.joinPleaOutcome(b);
    final counterpart = b.counterpart;
    if (answered && counterpart != null) return counterpart;
    node.joinAbandon(b, forField: identity); // S405 V4 (QR/NFC): ends entirely
    return null;
  }

  /// The answer (3) to [b] is there — accepted or declined. Public for the
  /// joins restored after a restart (`mailbox_first_contact.dart`).
  Future<void> joinComplete(
      Join b, Card card, Completer<Contact> result) async {
    joinForget(b); // it is answered: nothing more to restore (proposal E)
    final counterpart = b.counterpart;
    if (b.declined || !b.done || counterpart == null) {
      if (counterpart != null) crossingDrop(counterpart); // §15.5
      if (!result.isCompleted) {
        result.completeError(MailboxError('Join refused'));
      }
      return;
    }
    // ALL THREE addresses of the card are remembered (§15.2 → §6.3
    // `cardAddresses`, §7.1 "up to three addresses ... from the card"). Until
    // S390 ONE was selected here and the other two
    // irretrievably discarded; the ladder in the application therefore had
    // only step 1 (finding B-1).
    //
    // Since S390 the PROVEN route is no longer a third selection from the
    // card, but the address from which the answer (3) really came
    // ([Join.provenRoute]). `memory.dart` keeps `letzteIpv4` as
    // evidence — "a packet came from there" —, and a card address is a
    // claim. Until S390 the same wrong choice stood here as in
    // `first_contact.dart` (`oeffentlich ?? nachbar ?? lan`, finding B2-4):
    // behind CGNAT the address of a THIRD party thereby wandered into the
    // evidence role of the contact.
    //
    // S390: the type filter `beleg.typ == ipv4` has fallen here. It was the
    // precondition of a builder that threw at 16 bytes; since version
    // 12 `memory.dart` keeps the evidence typed (§6.3).
    final proof = b.provenRoute;
    final named = b.counterpartNeighbours;
    // §13.5.5: another s_AB than the held one — the pair starts without the
    // renewal parts held (as on the accepting side, `mailbox_pair.dart`);
    // otherwise both sides would form different K_AB.
    final keptRandom = crossingAnswered(counterpart, b.pairRandom!);
    pairStartsAnew(counterpart, keptRandom);
    // S452 N-3: the marks the contact takes from its card (§8.1) — once per join.
    report?.call('TRACE contact ${identifierFrom(counterpart).substring(0, 8)} '
        'from its card: keys ${card.readsKeys}, stamps ${card.readsStamps}, '
        'prekeys ${cardReadsPrekeys(card)}');
    pairBecomesContact(counterpart, held: true); // §9.3: placings go first
    contactRemember(counterpart,
        ip: proof?.address,
        port: proof?.port,
        cardsAddresses: card.ownAddresses,
        // Proposal E: the fixed neighbours the acceptance named (§9.2), else
        // the card's; the issuer's day keys from the acceptance, and the own
        // ones went in the request — the edge "new contact" (§8.2).
        neighbours: named.isNotEmpty
            ? named
            : card.neighbourAddress == null ? null : [card.neighbourAddress!],
        dayKey: b.counterpartDayKeys,
        dayKeySent: DateTime.fromMillisecondsSinceEpoch(
            b.requestWindow! * ProofOfWork.windowSeconds * 1000),
        // Proposal M: s_AB from the acceptance — or, after simultaneous
        // mutual requests, the one value the pair keeps (§15.5, D-154).
        pairRandom: keptRandom,
        readsKeys: card.readsKeys ? true : null, // S407: behind its line
        readsStamps: card.readsStamps ? true : null, // F10: `.s` behind it
        // S394-11: the name from the introduction in answer (3) — until then
        // the requester showed a placeholder until a later profile message.
        displayName: (b.counterpartIntroduction?.name ?? '').isEmpty
            ? null
            : b.counterpartIntroduction!.name);
    // D-161 (§4.3, §13.5.5): a re-contact's acceptance handed back the
    // renewal parts with s_AB — this side forms the same K_AB.
    pairPartsReturned(counterpart, acceptanceParts[b]);
    // EDGE (§8.1): the same reason as in `mailbox_pair.dart` — the code
    // contact→me exists only now, and the answer comes immediately.
    node.codeRoute.codesChanged();
    host.contactSeatsEdge(); // §5.2: the new contact may take a seat
    // EDGE: the same case as with an accepted request, only from the
    // joining side. Whoever already wrote before the join
    // should not wait until the next start. WITHOUT a condition: §8.2 carries
    // even without any address, and `giveUpAgain` knows the case
    // (`mailbox_outbound.dart`, finding B-2). A former group pair's placed
    // messages go too, sealed anew (§9.3, D-221, `mailbox_pair_contact.dart`).
    if (!pairContactStands(counterpart)) giveUpAgain(only: counterpart);
    // If the answer came from OUTSIDE the own segment, then someone stands there
    // right now who can say how one looks from outside oneself —
    // and that is the only way to get to the own public address.
    // In the LAN the question is not even asked: a neighbour in the same
    // segment only sees the LAN address.
    //
    // S390: here stood `istIpv4 && !istPrivat(…)`. Both were wrong. The
    // type filter never let a node that reaches its inviter via IPv6
    // ask for its own address — and §11.4 makes
    // this question the ONLY way there. `isPrivate` was moreover a
    // proxy: the comment above says "outside the own
    // segment", but `isPrivate` answers the other question ("is this fit
    // as a public address in a card", as its own
    // comment in `node_helpers.dart` also says) and returns `false` for EVERY 16 B address.
    // Now the function is asked that really carries the statement
    // and knows `fe80::/10`, `fc00::/7` and `169.254/16`.
    if (proof != null &&
        !outTheSegment(InternetAddress.fromRawAddress(proof.address))) {
      final learned = await node.publicAddressLearn(
          InternetAddress.fromRawAddress(proof.address), proof.port);
      // Edge for source 4 (§11.9): an own entry follows the address.
      if (learned != null) host.addressLearned();
    }
    if (!result.isCompleted) {
      result.complete(contactOrNull(identifierFrom(counterpart))!);
    }
  }
}
