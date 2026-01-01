/// Where the sender of step 3 sends (V4.2 §8.1; proposal "contacts as fixed
/// neighbours", version 3, rules 7 and 8, 6.2 "Sender behaviour").
///
/// The sender builds ONE `0x20` — the same for every fixed neighbour of the
/// recipient, since each holds the same codes — wraps it into ONE `0x22`
/// naming up to three next addresses (the recipient's fixed neighbours as
/// the recipient last told them, §9.2; for a first contact the card's
/// neighbour, §15.2) and sends that to its OWN fixed neighbour, which hands
/// the inner packet to each of them (`forward_detour.dart`).
///
/// ── NO NODE MAY BE BOTH HOPS ────────────────────────────────────────────
///
/// The first hop is never a node the recipient named: such a node holds the
/// recipient's codes (§8.1), takes the inner packet itself
/// (`Forwarder._heldHere`) and would see both ends. So the first hop is
///
///  1. the first own fixed neighbour the recipient did not name, else
///  2. an open neighbour that is not a contact's device and not named, else
///  3. — **last resort, named** — the shared node itself, the inner `0x20`
///     sent to it directly (the behaviour before this change). Delivery
///     works alone (§3.1): a node whose only neighbour is also the
///     recipient's would otherwise lose step 3, and with one neighbour the
///     post box cannot place either (two acknowledgements, §8.2). The
///     report says so each time.
///
/// ── THE RECIPIENT ITSELF IS NO HOP (S408) ───────────────────────────────
///
/// Since contact seats (§5.2) a sender's fixed neighbour is often the
/// recipient's own device. As first hop it takes the inner packet as its own
/// AND hands it on to the neighbours it named (`Forwarder._onDetour`), and
/// the one of them that holds its code hands it back: the recipient got the
/// packet by step 1, by its own unpacking and once more from its neighbour —
/// measured on `smoke_large_channel` (`berichte/S408-ROT-APP.md`, I6-2b): a
/// nudge three times, 37 packets for a post computed at 36 (§5.6). Step 3
/// runs via the fixed neighbours (§8.1); the recipient is reached by step 1.
/// [recipientAt] names the addresses where the recipient itself is; a
/// neighbour under one of them is never a first hop.
///
/// ── A HOP THAT DOES NOT ANSWER IS NO POSSIBLE HOP (S405) ────────────────
///
/// §8.1 takes the last resort where "the only POSSIBLE first hop" is a named
/// node. Until S405 an open neighbour counted as possible whether or not it
/// answered: the phone of 05.10.2026 sent its request, and every message,
/// to dead addresses while the one live node — the bootstrap, named by the
/// card — was never tried (`berichte/S405-VORLAGE-RUECKSCHRITT-ERSTKONTAKT.md`;
/// it worked on 24.09. before 122b8264). Owner decision 06.10.2026, variant
/// B: the plan lists every possible hop in order ([StepThreePlan.later]) and
/// the shared node as [StepThreePlan.resort]; when the shell reports that a
/// hop did not answer (`Shell.onSilent`), `code_send_retry.dart` hands the
/// same sending to the next, after the last to the shared node directly.
/// Cost: at most 3.2 s per silent candidate (four answer deadlines), at most
/// [kOpenSetAtMost] − 1 of them. A live link is tried first (OP-23).
///
/// Of the next addresses, one that is an own fixed neighbour is left out
/// (6.2: "a next address that is the sender's own fixed neighbour is left
/// out") — unless that leaves none; then the list stays, since the first hop
/// is none of them.
///
/// A sender without a fixed neighbour sends the `0x20` directly to each next
/// address in an own address family (§8.1, §11.1 V1).
///
/// A sender the recipient names, holding the code, hands the `0x20` to the
/// device directly ([heldHereFirst], D-110); a named sender never names its
/// own address in the `0x22`, held or not (S453 NA-1).
///
/// Pure function over lists; `node_codes.dart` applies it. A separate file
/// because `node_codes.dart` stands at the line budget.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/code_send_urgent.dart';
export 'package:mycelium/code_send_urgent.dart' show resortAtOnce, resortAtOnceLine; // D-127
import 'package:mycelium/neighbour.dart';
import 'package:mycelium/neighbour_list.dart';

/// The plan for one sending on step 3. [hop] `null`: the `0x20` goes
/// directly to each of [next]; otherwise one `0x22` naming [next] goes to
/// [hop]. [why] is for the report. [later]: the further possible hops in
/// order, tried when [hop] does not answer; [resort]: the shared node the
/// recipient named, which gets the inner `0x20` directly when none of them
/// answers (`null` if there is none, or [hop] is already the last resort).
typedef StepThreePlan = ({
  CardAddress? hop,
  List<CardAddress> next,
  String why,
  List<CardAddress> later,
  CardAddress? resort,
  // S429 measurement (45a.A01, S429-RCA-AGENT-F-45A.md M-1): the open set as
  // this plan saw it, with live markers and bars — for the hand-on report of
  // `code_send_retry.dart`, NOT part of [why] (the report of a fixed hop
  // names no open set).
  String open,
});

/// Whether the inner `0x20` goes to [resort] now, beside the first hop
/// [hop] — and the log line of that sending (§8.1: each is reported), or
/// `null`. Two cases, one way (§8.1 "Signals of a running call"): a call
/// signal whose first hop is not live ([urgent], D-127), and — always — the
/// signed bundle request of a recovering device ([resortToo], owner S450
/// E-5 RB-2 a): after a recovery the one node that holds the contact's
/// codes may be a fixed neighbour of the sender too, and the first hop may
/// hand the request to the lost device.
String? resortNowLine(bool urgent, bool resortToo, CardAddress hop,
    CardAddress? resort, bool Function(CardAddress) live) {
  if (resort == null || resort.equal(hop)) return null;
  if (resortToo) {
    return 'Step 3: signed bundle request also to the last resort $resort '
        'at once, beside the first hop $hop (§8.1, §15.1); this node sees '
        'both ends of this request';
  }
  return resortAtOnce(urgent, hop, resort, live)
      ? resortAtOnceLine(resort, hop)
      : null;
}

/// The open set with the neighbours whose link is live first (OP-23, S398):
/// a silent intermediary loses step 3 until the requester collects at its
/// next edge (lab E/O2, T2: 25.9 s). The draw (§5.2) stays the order within
/// each group; without a live neighbour nothing changes. [live]:
/// `Node.linkLive` — a key heard within the link silence (`Shell.stands`).
List<Neighbour> liveFirst(List<Neighbour> open, bool Function(Neighbour) live) =>
    [...open.where(live), ...open.where((n) => !live(n))];

/// Whether the list entry [n] is the node under [c] beyond its own
/// addresses — two entries of one node (§11.8 "A neighbour is a node, not an
/// address").
typedef SameNode = bool Function(Neighbour n, CardAddress c);

/// [SameNode] by [nodeOf] (`Readiness.nodeOf`: the addresses of one entry
/// and, within this run, those that named the same node identifier, §11.8).
/// Until C17 step 3 compared per entry: N fixed under 127.0.0.1 and named
/// by the recipient was the first hop under its segment address (P4 O-1).
SameNode sameNodeBy(String Function(InternetAddress a, int port) nodeOf) =>
    (n, c) {
      final k = nodeOf(InternetAddress.fromRawAddress(c.address), c.port);
      return n.addresses.any((x) => nodeOf(x.address, x.port) == k);
    };

/// Why the open neighbour [o] cannot be the first hop of step 3, or `null`
/// if it can: it holds a seat, is a contact's device, or the recipient
/// named it — under any address of its node (no node may be both hops).
/// [reach]: its address this node can send to.
String? _openBar(Neighbour o, CardAddress? reach, bool Function(Neighbour n) named,
        bool Function(Neighbour n) contact) =>
    reach == null
        ? 'no socket'
        : o.seated
            ? 'seated'
            : contact(o)
                ? 'contact'
                : named(o)
                    ? 'named'
                    : null;

/// The addresses of the neighbours that can be a hop (§8.1 "No node may be
/// both hops"), in order: the own fixed ones, then the open ones; never a
/// node [named] by the recipient, never the [recipient]. Step 3 and the post
/// box (§8.2, `node_box_way.dart`) choose from the same lists.
({List<CardAddress> viaFixed, List<CardAddress> viaOpen}) possibleHops({
  required List<Neighbour> fixed,
  required List<Neighbour> open,
  required CardAddress? Function(Neighbour n) reach,
  required bool Function(Neighbour n) named,
  required bool Function(Neighbour n) recipient,
  required bool Function(Neighbour n) contact,
}) =>
    (
      viaFixed: [
        for (final f in fixed)
          if (!named(f) && !recipient(f))
            if (reach(f) case final a?) a,
      ],
      viaOpen: [
        for (final o in open)
          if (!recipient(o) && _openBar(o, reach(o), named, contact) == null)
            reach(o)!,
      ],
    );

/// At most this many candidates are listed in the step-3 report.
const int _kNoteMax = 8;

/// Diagnosis for the `Step 3:` report (S398 lab run 2, finding 2: Alice →
/// Carol took 2 min 7 s via a dead intermediary, and the log could not say
/// whether a live one existed): the open set in the order step 3 tried it,
/// each with its live marker and, if it cannot be the hop, why. Log only.
String _openNote(List<Neighbour> open, bool Function(Neighbour n) live,
    CardAddress? Function(Neighbour n) reach, bool Function(Neighbour n) named,
    bool Function(Neighbour n) contact) {
  final shown = [
    for (final o in open.take(_kNoteMax))
      '${reach(o) ?? o.sendAddress} ${live(o) ? "live" : "silent"}'
          '${switch (_openBar(o, reach(o), named, contact)) {
        null => '',
        final b => ' $b',
      }}',
  ];
  final more = open.length > _kNoteMax ? ', …' : '';
  return '; open set ${open.where(live).length} of ${open.length} live'
      '${shown.isEmpty ? '' : ': ${shown.join(', ')}$more'}';
}

/// §8.1 "Sender behaviour": "A sender that is itself one of the recipient's
/// named fixed neighbours holds the recipient's codes and hands the `0x20` to
/// the recipient's device directly, as forwarder step 2 does; its `0x22`
/// names only the other neighbours" (D-110, owner 07.11.2026).
///
/// Whenever [next] names this node ([self]: an own interface, the confirmed
/// public address of §7.3 or one the shell proved, `ownTarget`), what comes
/// back is [next] without the own addresses: the rest for the `0x22`, empty
/// when the recipient named no other neighbour (then step 3 sends nothing;
/// step 4 leaves on its own, §3.4). The direct way needs both conditions
/// together: this node is named, and [device] — the device that registered
/// the code HERE (`CodeTable.who`) — is known; then [direct] gets the
/// device's address. Named without holding the code (S453 NA-1: the
/// recipient named this node while its `0x24` never arrived here), a `0x22`
/// to the own address could only come back here and be answered `0x21`
/// (forwarder step 3) — it never delivered. Not named: [next] unchanged.
///
/// Holding the code alone is not enough: a former fixed neighbour keeps a
/// device's codes until the end of the day after their day (§8.1) without
/// being named any more, and sent a second copy (`smoke_code_route` 3, S414:
/// two copies instead of one).
///
/// Until D-110 the sender wrapped the `0x20` into a `0x22` to its OWN address
/// through its first fixed neighbour. In the field that neighbour could not
/// reach the sender's public address, and the receipt waited 2 h 18 min for
/// the recipient's next collection (`berichte/S414-RCA-LAUF-NETZ.md`
/// finding 1, E2E AVM 3.07; the sender knew that address as its confirmed
/// public one since 17:20:44). An own address [self] does not recognise
/// leaves the sending as before.
List<CardAddress> heldHereFirst(
    ({InternetAddress address, int port})? device, List<CardAddress> next,
    {required bool Function(CardAddress a) self,
    required void Function(CardAddress to) direct,
    String code = '',
    void Function(String)? report}) {
  if (!next.any(self)) return next;
  final rest = [for (final a in next) if (!self(a)) a];
  if (device == null) {
    report?.call('Step 3: code $code is not registered here although the '
        'recipient named this node — own address left out of the 0x22 (§8.1)'
        '${rest.isEmpty ? ', no 0x22' : ''}');
    return rest;
  }
  final to = CardAddress(Uint8List.fromList(device.address.rawAddress), device.port);
  direct(to);
  report?.call('Step 3: code $code is registered here — this node is a '
      'neighbour the recipient named; 0x20 directly to its device $to (§8.1, '
      'forwarder step 2)${rest.isEmpty ? ', no 0x22' : ''}');
  return rest;
}

/// See the file header. [fixed]: the own fixed neighbours in order
/// (`Neighbourhood.fixedNeighbours`); [open]: the open set; [recipient]: the
/// recipient's fixed neighbours; [contact]: is a neighbour a contact's
/// device; [speaks]: has this node a socket for the address's family.
/// [live]: `Node.linkLive` — given, the open set is taken live first
/// ([liveFirst], OP-23) and the report of an open hop or the last resort
/// names the open set with its live markers (S398 lab run 2, finding 2).
/// [sameNode]: given, "named" and "own fixed neighbour" are judged per node
/// ([sameNodeBy]), not per list entry (C17 U-2).
/// `null`: no next address, or none this node could send to.
StepThreePlan? stepThreePlan({
  required List<Neighbour> fixed,
  required List<Neighbour> open,
  required List<CardAddress> recipient,
  required bool Function(Neighbour n) contact,
  required bool Function(CardAddress a) speaks,
  bool Function(Neighbour n)? live,
  NeighbourAddress? Function(Neighbour n)? answering,
  SameNode? sameNode,
  List<CardAddress> recipientAt = const [],
}) {
  final named = neighbourListClean(recipient);
  if (named.isEmpty) return null;
  if (live != null) open = liveFirst(open, live);
  if (fixed.isEmpty) {
    final direct = [for (final a in named) if (speaks(a)) a];
    return direct.isEmpty
        ? null
        : (
            hop: null,
            next: direct,
            why: '0x20 direct (no own fixed neighbour)',
            later: const <CardAddress>[],
            resort: null,
            open: '',
          );
  }
  bool isNode(Neighbour n, CardAddress c) =>
      n.knows(c) || (sameNode?.call(n, c) ?? false);
  bool isNamed(Neighbour n) => named.any((c) => isNode(n, c));
  bool clear(Neighbour n) => !isNamed(n);
  bool isRecipient(Neighbour n) => recipientAt.any((c) => isNode(n, c));
  // The address that answered in this run first (§6.2, §11.8; field
  // 09.10.2026: a named public address silent from the own LAN, the
  // private one of the same node answering), then the first one that can
  // be sent to.
  CardAddress? answered(Neighbour n) => switch (answering?.call(n)) {
        final a? when speaks(a.asCardAddress) => a.asCardAddress,
        _ => null,
      };
  CardAddress? reach(Neighbour n) {
    if (answered(n) case final c?) return c;
    for (final a in n.addresses) {
      final c = a.asCardAddress;
      if (speaks(c)) return c;
    }
    return null;
  }

  final openSeen =
      live == null ? '' : _openNote(open, live, reach, isNamed, contact);
  final ownLeftOut = [
    for (final a in named)
      if (!fixed.any((f) => isNode(f, a))) a,
  ];
  final next = ownLeftOut.isEmpty ? named : ownLeftOut;
  // The shared node, sent to directly — the last resort (§8.1): the first
  // own fixed neighbour the recipient named.
  //
  // The ADDRESS is the one of that node that answered in THIS run, then the
  // one the recipient named (for a first contact: the card's), not the
  // first one remembered for that neighbour. Field test
  // 06.10.2026: the phone (LTE, WLAN off) remembered the bootstrap first
  // under its old private LAN address and sent the last resort there —
  // nothing arrived. Up to 9a1bced5 the 0x20 went to the card's address.
  CardAddress? resort;
  for (final f in fixed) {
    if (clear(f)) continue;
    resort ??= answered(f);
    for (final a in named) {
      if (f.knows(a) && speaks(a)) {
        resort ??= a;
      }
    }
    resort ??= reach(f);
  }
  final (:viaFixed, :viaOpen) = possibleHops(
      fixed: fixed,
      open: open,
      reach: reach,
      named: isNamed,
      recipient: isRecipient,
      contact: contact);
  final hops = [...viaFixed, ...viaOpen];
  if (hops.isNotEmpty) {
    final note = viaFixed.isNotEmpty || live == null
        ? ''
        : _openNote(open, live, reach, isNamed, contact);
    return (
      hop: hops.first,
      next: next,
      why: viaFixed.isNotEmpty
          ? '0x22 via the own fixed neighbour'
          : '0x22 via an open non-contact neighbour (every own fixed neighbour '
              'is one the recipient named$note)',
      later: hops.skip(1).toList(),
      resort: resort,
      open: openSeen,
    );
  }
  if (resort != null) {
    final note =
        live == null ? '' : _openNote(open, live, reach, isNamed, contact);
    return (
      hop: null,
      next: [resort],
      why: '0x20 to the own fixed neighbour, which the recipient named too — '
          'LAST RESORT, that node sees both ends (no other hop$note)',
      later: const <CardAddress>[],
      resort: null,
      open: openSeen,
    );
  }
  return null;
}
