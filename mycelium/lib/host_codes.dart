/// The seam between the host and steps 3 and 4 (V4.2 §8.1, §8.2;
/// proposal M from S391, wired in S392).
///
/// `node_codes.dart` and `node_post_box.dart` are built, but they
/// know nothing about identities. What only a mailbox knows — under
/// which codes packets for it come, which day key a contact
/// has published, to which identifier a contact belongs at all —
/// they fetch via callbacks. Those are set here, and only here: the
/// [Host] is the only place that holds BOTH, the node and all
/// mailboxes (§4.5.1 — one daemon, one port, all identities active).
///
/// Until S392 nobody set them. The default values deliver the empty list
/// and `null`; with that the node denied its own codes
/// (`isOwnCode` always `false`), registered pure noise with its fixed neighbour,
/// and step 4 dropped out with "no contact" — for a contact reachable only
/// via the internet **not a single** packet went
/// out (`berichte/S392-M1-VERDRAHTUNG-FAKTEN.md`).
///
/// A separate file because `host.dart` stands at the 400-line limit
/// (`mycelium/README.md`, `scripts/check-mycelium-rules.sh`). It gets by with the
/// public side of the host: [Host.mailboxes] and [Host.node].
///
/// ── NO CLOCK ────────────────────────────────────────────────────────
///
/// No packet at idle (working rule 5). [codesChanged] empties the day cache
/// and forgets the registration state; the registration then goes out as
/// `0x24` packets to each fixed neighbour, each answered with `0x25`
/// (§8.1, `CodeRoute.edge`, `code_registration_send.dart`) — at the edges
/// of §8.1 only, never inside cover (§5.5). The UTC day change is one of
/// those edges: one timer per day (`UtcDayEdge`).
library;

import 'package:mycelium/code_registration_former.dart';
import 'package:mycelium/mailbox_recovery_pairs.dart';
import 'package:mycelium/node_post_box.dart';
import 'package:mycelium/node_helpers.dart' show hexFrom;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_pair.dart';
import 'package:mycelium/mailbox_group_pair.dart';
import 'package:mycelium/mailbox_edge.dart';
import 'package:mycelium/mailbox_rotation.dart';
import 'package:mycelium/mailbox_start.dart' show MailboxDetails;
import 'package:mycelium/day_key_notice.dart' show DayKeyNotice;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/where_are_you_answer.dart' show WhereAreYouAnswer;
import 'package:mycelium/host.dart';
import 'package:mycelium/neighbour_keys.dart' show NeighbourKeysContact;
import 'package:mycelium/own_ring.dart' show ownRingInbound;

extension HostCodes on Host {
  /// The node-wide callbacks of steps 3 and 4. Called from
  /// `Host._wireUp()`, once — the closures read [mailboxes]
  /// only on call, so a mailbox registered later counts along without
  /// renewed wiring (the same construction as `knoten.gruppenEmpfang`).
  void codesWireUp() {
    // §8.1: the codes of this DEVICE are the union over all
    // registered identities — the neighbour knows no identities. With them
    // the own-device code from each other own device towards this one
    // (§14.7, D-46: the mirror of a call signal, `own_ring.dart`).
    node.codeRoute.inboundCodes = (day) => [
          for (final p in mailboxes) ...[
            ...p.inboundCodes(day),
            ...ownRingInbound(p.identity, day),
          ],
        ];
    // §13.2.1 (D-70): what the FORMER fixed neighbours are told after a
    // recovery — the codes of the restored contacts that still wait.
    node.codeRoute.waitingCodes =
        (day) => [for (final p in mailboxes) ...p.recoveryInboundCodes(day)];
    // §8.1/§4.3 (AS-2): `K_AB` depends on BOTH founding keys — on the
    // contact AND on the sending identity. Therefore exactly
    // its mailbox is asked, never "the first one that knows the contact": that delivered
    // a silently wrong code with several identities. The same rule
    // and the same construction as `node.routesTo` (`host.dart`).
    node.codeRoute.pairFrom =
        (contact, from) => mailboxFor(from)?.pairFrom(contact);
    // §8.1 `0x23` (AS-3): the content is the own fixed neighbour address,
    // sealed symmetrically under `K_AB` — 47 B (IPv4) or 59 B (IPv6),
    // 1140 B are allowed. Only the identity that searches may seal,
    // because `K_AB` depends on BOTH founding keys (§4.3); therefore
    // [from], as with `pairFrom` and for the same reason.
    //
    // On 22.09.2026 a producer stood here briefly that built a whole
    // MESSAGE (hybrid envelope, 7752 B). It fell the same day:
    // a `0x23` is ONE part, and the hybrid overhead with a fixed
    // 7736 B is too large for every payload — even for the empty one. §8.1 says
    // "one part, no message inside"; that was not a recommendation but
    // the build rule. Reasoning for the seal: `mailbox_pair.dart`,
    // at `suchContentSeal`.
    node.codeRoute.whereAreYouContent =
        (contact, from) => mailboxFor(from)?.whereAreYouContent(contact);
    // S462 GJC-1 (§8.1 "Sender behaviour", §9.3): the recipient's codes
    // arrived, and a sending whose step 3 left no packet goes again — its
    // mailbox, the SENDING identity's (as with `pairFrom`), seals it anew:
    // a day-key notice, else an open message of the history. S466 T-76P3-1
    // (owner S466 E-6, §9.3): one whose post box copy is placed or still
    // being placed goes on steps 1 and 3 only — the copy stands.
    node.codeRoute.sendAgainSealed = (o) {
      final p = mailboxFor(o.from);
      if (p == null || p.dayKeyNoticeHeldNow(o.s)) return;
      if (o.s.placed != false) return p.sendStepThreeHeldNow(o.to, o.s);
      p.sendAgainHeldNow(o.to, o.s);
    };
    // The opposite direction. Unlike when sending, the arriving
    // packet names NO identity — it only carries the code (proposal M). So
    // ask every mailbox until one has a contact that sends under
    // this code AND whose `K_AB` opens the seal. A
    // foreign mailbox cannot deliver anything silently wrong here: it
    // does not find the code, and if it found it, the seal would not
    // open (Poly1305).
    // The days around the code route's clock — the one that formed the
    // codes `isOwnCode` affirmed (S407-R).
    node.codeRoute.whereAreYouAccept = (code, content) {
      final now = node.codeRoute.now();
      for (final p in mailboxes) {
        if (p.whereAreYouAccept(code, content, now: now) != null) return true;
      }
      return false;
    };
    // §8.2: the day pubkey depends on the contact of ONE mailbox. A
    // foreign one delivers `null` (it does not know the contact) or the same
    // value (the day key belongs to the counterpart, not to me) — the
    // first hit is therefore right, unlike with `pairFrom`, where the
    // pair secret depends on BOTH founding keys (§4.3).
    node.dayPkFrom = (contact, day) {
      for (final p in mailboxes) {
        final pk = p.dayPkFrom(contact, day);
        if (pk != null) return pk;
      }
      return null;
    };
    // Step 4 names the identifier, never the sending identity — so ask every
    // mailbox until one knows the contact. A line join's request never asks
    // here: it carries its invitation value (`node_step_four.dart`, OP-20).
    node.contactFrom = (identifier) {
      final hex = hexFrom(identifier);
      for (final p in mailboxes) {
        final k = p.contactOrNull(hex)?.address ??
            p.groupPairOrNull(hex)?.address; // §8.2: group pairs too (§4.3)
        if (k != null) return k;
      }
      return null;
    };
    // §8.2 (proposal 6.4): step 4 leaves post first with the recipient's
    // fixed neighbours as it told them — the first mailbox that knows it —
    // and never with the recipient's own device (OP-19 part B: last seen and
    // card addresses, only to leave them out).
    node.neighboursFrom = (contact) {
      for (final p in mailboxes) {
        final k = p.contactOrNull(identifierFrom(contact));
        if (k != null) {
          return (
            named: k.neighbours,
            at: [if (k.lastSeen case final s?) s, ...k.cardsAddresses],
          );
        }
        // A group pair has no device address to leave out, only the
        // neighbours it named (via the inviter or in its messages).
        final g = p.groupPairOrNull(identifierFrom(contact));
        if (g != null) return (named: g.neighbours, at: const []);
      }
      return (named: const [], at: const []);
    };
  }

  /// What connects a newly admitted mailbox with steps 3 and 4.
  /// Called from `Host._admit`, once per mailbox.
  void codesAdmit(Mailbox p, MailboxDetails a) {
    p.underCodeSend = node.codeRoute.underCodeSend; // §8.1
    // §9.2 (proposal rule 5): the fixed neighbours ride sealed in every
    // message and acknowledgement of this identity, as IT names them (D3),
    // and a contact's arrive the same way.
    p.identity.messages
      ..ownNeighbours = p.namedFor // keyed only to whom reads it (S407)
      ..onNeighbours = p.neighboursCame
      // Only a first copy's list is heard (§9.2, owner 14.11.2026, S423):
      // the identity's received memory says which copy came before.
      ..known = ((identifier) => p.histories.store.incomingKnown(identifier))
      ..onWhereAreYouAnswer = p.whereAreYouAnswered; // §8.1, D-76
    if (keyTakeoverGiven(a) case final t?) p.rotationCatchUp(t); // §4.5.4
    p.dayKeyDistribute(); // §8.2, edge "mailbox registered"
    // EDGE: this mailbox brings codes along (contacts, invitations,
    // open joins). Without it the day cache of
    // `isOwnCode` would stay on the old set for up to one second, and
    // a packet arriving immediately under one of the new codes would be
    // rejected (`node_codes.dart`, throttle `_freshComputed`).
    node.codeRoute.codesChanged();
  }

  /// EDGE "the user opens the application" (§8.2 "When the recipient
  /// asks"): what rests goes again — own messages neither acknowledged nor
  /// placed and the day-key notices still due (§9.3, `mailbox_edge.dart`;
  /// S403 finding 2, S407-OLAPPW W-2) — then the post box is asked. Called
  /// by the application's life cycle (`lib/main.dart`) and by the window
  /// opening at the background service (`lib/service_daemon.dart`). Sends
  /// nothing again when nothing is due.
  Future<void> applicationOpened() {
    for (final p in List.of(mailboxes)) {
      p.atEdge();
    }
    return node.collect();
  }

  /// Edge "mailbox deregistered": its codes no longer apply. Called
  /// from `Host.deregister`, AFTER the removal from the list — otherwise
  /// the recomputation would register exactly the codes again that have just
  /// dropped away.
  void codesDeregistered() => node.codeRoute.codesChanged();
}
