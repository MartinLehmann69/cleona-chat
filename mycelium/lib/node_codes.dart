/// Step 3 via codes at the node (V4.2 §8.1; proposal M, S391).
///
/// Here is wired what is built individually:
///
/// * the **forwarder** (`forward.dart`) — with the own codes, the code table and the neighbours of this node;
/// * the **code table** (`code_table.dart`) — filled from the registrations that arrive as `0x24`, each answered with `0x25`;
/// * the **registration** (`code_registration.dart`, `code_registrants.dart`, `code_registration_send.dart`) — `0x24`
///   packets of its own to EACH fixed neighbour, at the edges of §8.1 only, never inside cover (§5.5);
/// * the **sender** — compute the code, ONE `0x20` for the fixed neighbours of the recipient, inside ONE `0x22` to the own
///   fixed neighbour (`code_send.dart`: no node is both hops);
/// * the **route loss** — remember `0x21`, and if no receipt came from step 4 either within [kRouteLossWindow], ONE `0x23`
///   (at most one per contact per [kSuchInterval]); a signed bundle request without its bundle too (D-203,
///   `mailbox_recovery_plea_search.dart`).
///
/// The mailboxes deliver via four callbacks what only they know ([CodeRoute.inboundCodes], [CodeRoute.pairFrom],
/// [CodeRoute.whereAreYouContent], [CodeRoute.whereAreYouAccept]). As long as nobody sets them, this node has no codes,
/// and step 3 is dropped for every sending. Since S392 they are set in `host_codes.dart` — there and only there, because
/// only the host holds the node AND all mailboxes. Two of them take the sending identity along; the reasoning is at the
/// fields.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/code_registration_former.dart';
import 'package:mycelium/address.dart';
import 'package:mycelium/code_own.dart';
import 'package:mycelium/code_registration.dart';
import 'package:mycelium/code_registrants.dart';
import 'package:mycelium/code_registration_send.dart';
import 'package:mycelium/code_table.dart';
import 'package:mycelium/code_move.dart';
import 'package:mycelium/card_address.dart';
import 'package:mycelium/code_send.dart';
import 'package:mycelium/code_send_held_now.dart';
import 'package:mycelium/code_send_not_held.dart';
import 'package:mycelium/code_send_retry.dart';
import 'package:mycelium/node.dart';
import 'package:mycelium/neighbour_keys.dart';
import 'package:mycelium/node_outside.dart' show NodeOutside;
import 'package:mycelium/node_silence.dart';
import 'package:mycelium/node_helpers.dart' show hexFrom, shortFrom, ownTarget;
import 'package:mycelium/ladder.dart' show Shipment, endedOf;
import 'package:mycelium/pair.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/split.dart' show kMaxPayload, SendEnd;
import 'package:mycelium/split_trace.dart' show traceHandOn;
import 'package:mycelium/forward.dart';
import 'package:mycelium/forward_family.dart';

/// How long after a `0x21` a receipt (also from step 4) is waited for before ONE `0x23` goes out.
const Duration kRouteLossWindow = Duration(seconds: 60);

/// At most one `0x23` per contact in this interval (§8.1).
const Duration kSuchInterval = Duration(hours: 1);

/// The largest content of a `0x23` — it is ONE part.
const int kSuchContentAtMost = kMaxPayload - 18;

/// `K_AB`, the contact's fixed neighbours as it last told them (§9.2), its founding key (§4.3).
typedef PairAnswer = ({Uint8List kAB, List<CardAddress> neighbours, Uint8List foundingPk});

class CodeRoute {
  final Node _k;

  /// All inbound codes of all mailboxes on the UTC day.
  List<Uint8List> Function(int day) inboundCodes = (_) => const [];
  Iterable<Uint8List> Function() replyCodes = () => const []; // one-time reply codes of own requests (§15.1, node_bundle_plea_signed.dart)

  /// Pair secret and current fixed neighbours of a contact, asked for the SENDING identity [from]. Both are
  /// required: `K_AB` depends on BOTH founding keys (§4.3); with only the contact the setter would guess the
  /// sending identity and deliver a silently WRONG code. The same rule as `Node.routesTo` (`host.dart`).
  PairAnswer? Function(Address contact, Address from) pairFrom = (_, __) => null;

  /// A `0x23` content that arrived under an own code: opened under `K_AB`, the sender's fixed neighbours remembered;
  /// `true` if it opened. Only the mailboxes know which contact sends under the code (`mailbox_pair.dart`).
  bool Function(Uint8List code, Uint8List content) whereAreYouAccept = (_, __) => false;

  /// The sealed content "my fixed neighbours" for a `0x23`, sealed BY the identity [from] to [contact] — [from] as with
  /// [pairFrom], and more compelling: the seal depends on `K_AB`; a guessed mailbox would seal under another identity's
  /// `K_AB`, the seal would not open, and two identities would be linked towards the contact.
  Uint8List? Function(Address contact, Address from) whereAreYouContent = (_, __) => null;
  void Function(OpenSending o) sendAgainSealed = (_) {}; // S462 GJC-1: its mailbox sends it again (host_codes.dart)

  /// Every packet of step 3 and every registration piece that arrives here ([out] `false`) or goes out — for probes.
  void Function(Uint8List packet, bool out)? recording;

  DateTime Function() now = DateTime.now; // this and the next: changeable ONLY for tests
  Duration routeLossWindow = kRouteLossWindow;

  final CodeTable table;
  late final Forwarder forwarder;
  late final Registrants registrants = Registrants((n) => Registrant( // D-70
      isFormerTarget(n) ? waitingCodesAt : _ownAt, device: _k.devicesCode));

  late final OwnCodes _own = OwnCodes(() => _ownAt, () => now);
  final Map<String, List<({Shipment s, Address to, Address from})>> _open = {};
  final Map<String, DateTime> searched = {}; // own 0x23 per contact (D-76 reads)
  final List<Timer> _clocks = [];

  /// A first hop that does not answer hands on (S405, `code_send_retry.dart`).
  late final StepThreeRetry retry = StepThreeRetry(_out, _k.report);

  /// Counters for probes and the network statistics — read only.
  int stepThreeSent = 0, withoutCode = 0, searchSent = 0;

  CodeRoute(this._k) : table = CodeTable(report: _k.report) {
    forwarder = Forwarder(
      isOwnCode: isOwnCode,
      codeSearch: table.who,
      registered: (a, port) => table.deviceAt(a, port) != null,
      neighbours: () => _k.neighbourhood.asEntries,
      isSelf: (a, port) => isSelf(_k, a, port),
      nextStep: (next, from, port) => familyStep(_k, next, from, port), // V5
      // Others' traffic, bounded per target (§20.2; beyond it 0x21, §8.1, 2); its end is only watched for TRACE (S412 D-1).
      send: (p, target, port) => traceHandOn(_k.report, p, target, port, _out(
          p, CardAddress(Uint8List.fromList(target.rawAddress), port), foreign: true)),
      full: _k.flowRefuses,
      onTarget: _onTarget,
      onSuchTarget: _onSuchTarget,
      onUnknown: _onUnknown,
      report: _k.report,
    );
    registration = RegistrationSend(_out,
        neighbour: (id) =>
            _k.neighbourhood.fixedNeighbours.where((n) => n.id == id).firstOrNull,
        speaks: _k.speaks, stands: (id) => isFormerId(id) || _k.neighbourhood.all.any((n) => n.id == id),
        silence: _k.silence, // §11.3a: repeats and failure in the transport
        confirm: (a, port) => _k.neighbourhood.confirm(a, port, DateTime.now()),
        report: _k.report)
      ..onRecordKey = _k.recordKeyLearn ..onUnanswered = registrants.unheard;
    // Edges (§8.1): a new fixed neighbour, and the answer of one that left a list without 0x25 (D-198).
    _k.neighbourhood.observe(removed: (_) => edge(), onConfirmed: (n) { registrants.heard(n.id); edge(); });
    _day.arm();
  }

  int get _today => utcDay(now());

  late final RegistrationSend registration; // sending, answer, re-send of the 0x24 pieces (§8.1)

  /// The edge "the UTC day changes" (§8.1).
  late final UtcDayEdge _day = UtcDayEdge(edge, () => now());

  /// A packet of kinds `0x20`–`0x25` from the wire (`node_helpers.dart`).
  bool receive(Uint8List packet, InternetAddress from, int fromPort) {
    recording?.call(packet, false);
    if (packet[0] == kinds.kRegistration) return _onRegistration(packet, from, fromPort);
    if (packet[0] == kinds.kRegistered) return registration.answer(packet, from, fromPort);
    return forwarder.receive(packet, from, fromPort);
  }

  Future<SendEnd> _out(Uint8List packet, CardAddress destination,
      {bool foreign = false, bool Function()? ended}) {
    recording?.call(packet, true);
    return _k.rawSend(packet, destination, foreign: foreign, ended: ended);
  }

  // ── Own codes ───────────────────────────────────────────────────────

  List<Uint8List> _ownAt(int day) => [...inboundCodes(day), ...replyCodes()];

  /// Does [code] belong to a mailbox of this device (`code_own.dart`)?
  bool isOwnCode(Uint8List code) => _own.contains(code);

  /// Edge of the mailboxes: a contact, an invitation was added or
  /// removed. Registers the whole list anew, NOW: §15.2 wants a card's code
  /// at the neighbour before the card leaves the device, and a first
  /// contact's reply code must be there before the bundle comes back.
  void codesChanged() {
    _own.clear();
    newRegister();
  }

  /// The whole registration anew — even if nothing has changed (edges
  /// network change, where the neighbour sees a new source address, and a
  /// `0x23` under an own code, where a registration was lost).
  void newRegister() {
    registrants.forget();
    edge();
  }

  // ── Registration ────────────────────────────────────────────────────

  /// A `0x24`: the codes go into the table under the device code, the source
  /// address with them (§8.1), and the piece is answered with `0x25` to
  /// where it came from. An unreadable one is discarded unanswered (§11.6).
  bool _onRegistration(Uint8List packet, InternetAddress from, int fromPort) {
    final at = '${from.address}:$fromPort';
    final a = registrationRead(Uint8List.sublistView(packet, 1));
    if (a == null) {
      _k.report('0x24 registration from $at unreadable — discarded');
      return false;
    }
    final taken = table.register(a.device, from, fromPort, a.day, a.codes);
    codeMoveAsk(_k, a.device, from, fromPort); // §11.8.9: moves only on an answer
    final by = CardAddress(Uint8List.fromList(from.rawAddress), fromPort);
    _k.registrationShown(by, a); // S407 keys, F10 stamps: a contact's device shows them
    final e = a.readsEvidence ? _k.reachabilityEvidenced : null; // D-113: only to whom reads it
    final kp = e == true && a.readsStamps && _k.keeperCapable; // R-1 a: not to 4.2.8/4.2.9
    _out(registeredPacket(a.day, a.piece, a.readsKey ? _k.publisherKey : null, e, kp), by);
    _k.report('0x24 registration from $at: piece ${a.piece + 1}/${a.pieces} day ${a.day}, '
        '$taken/${a.codes.length} accepted, first ${a.codes.isEmpty ? "-" : shortFrom(hexFrom(a.codes.first))}, table '
        '${table.countCodes} code(s) / ${table.countDevices} device(s) — 0x25 back'
        '${e == null ? "" : ", evidence ${e ? (kp ? 3 : 1) : 0}"}');
    heldNowDue(a.codes, _open, self: (t) => ownTarget(_k, t), report: _k.report).forEach(sendAgainSealed); // §8.1, S462 GJC-1
    return true;
  }

  /// An edge (list, day, fixed neighbours, network change): the pieces EACH
  /// fixed neighbour — and each former one after a recovery (§13.2.1,
  /// `code_registration_former.dart`) — lacks go out now as `0x24` (§8.1);
  /// cover carries none (§5.5), and delivery needs no cover (§3.1).
  void edge() {
    final fixed = _k.neighbourhood.fixedNeighbours;
    final all = [...fixed, ...formerTargets(fixed)];
    for (final f in all) {
      final pieces = <Uint8List>[];
      for (var i = 0; i < 2 * kCodesPerDay ~/ kCodesPerPiece; i++) {
        final p = registrants.next(all, (f.address, f.port), _today);
        if (p == null) break;
        pieces.add(p);
        registrants.sent();
      }
      registration.send(f, pieces);
    }
  }

  // ── Sender ──────────────────────────────────────────────────────────

  /// Code and the recipient's fixed neighbours for a sending from [from] to
  /// [to] — `null` if no pair secret is known.
  ({Uint8List code, List<CardAddress> neighbours})? codeFor(Address to, Address from) {
    final p = pairFrom(to, from);
    if (p == null) return null;
    return (code: pairCode(p.kAB, fromPk: foundingPk(from), toPk: p.foundingPk, day: _today), neighbours: p.neighbours);
  }

  /// [underCodeSendTo] with the one neighbour a card names — first contact (M1, §15.2) and its way back. [firstContact]:
  /// the `0x20` also goes to [neighbour] at once, in parallel to the first hop (§8.1; S457 K10-2 a, E-21/E-22).
  void underCodeSend(Uint8List code, CardAddress neighbour, Uint8List packet, {bool firstContact = false}) {
    underCodeSendTo(code, [neighbour], packet);
    if (!firstContact || ownTarget(_k, neighbour)) return;
    _out(Forwarder.build(code: code, content: packet), neighbour, ended: endedOf(packet));
    _k.report('Step 3: first contact also to the card neighbour $neighbour at once (§8.1)');
  }

  /// Sends [packet] under [code] to the recipient's fixed neighbours [next] — named itself and holding
  /// the code, first to its device (D-110), then ONE `0x22` via the own fixed neighbour, without one directly (§8.1,
  /// the choice of the first hop: `code_send.dart`; never [recipientAt], S408). [resortToo]: also to the last resort at once (§8.1, signed bundle request). Returns whether a packet left (S459 L2-15b, §9.1).
  bool underCodeSendTo(Uint8List code, List<CardAddress> next, Uint8List packet, {List<CardAddress> recipientAt = const [], bool urgent = false, bool resortToo = false}) {
    final inside = Forwarder.build(code: code, content: packet), over = endedOf(packet); var held = false; // S459 L2-15b: the direct 0x20 left
    next = heldHereFirst(table.who(code), next, code: shortFrom(hexFrom(code)), report: _k.report,
        direct: (a) { held = true; _out(inside, a, ended: over); }, self: (a) => ownTarget(_k, a)); // §7.3 public address too
    if (next.isEmpty) return held;
    final n = _k.neighbourhood;
    final plan = stepThreePlan(
        fixed: n.fixedNeighbours,
        open: n.openSet(), live: _k.linkLive, // OP-23 live first; L2-2 note
        answering: _k.readiness.answeringAddress, // §6.2: what answered first
        recipient: next, recipientAt: recipientAt, // the recipient is no hop (S408)
        contact: n.isContactDevice, sameNode: sameNodeBy(_k.readiness.nodeOf), // C17 U-2
        speaks: (c) => _k.speaks(InternetAddress.fromRawAddress(c.address)));
    if (plan == null) {
      _k.report('Step 3: no next address this node can reach (${next.join(", ")}) — not sent (§11.1)');
      return held;
    }
    final hop = plan.hop;
    stepThreeSent++;
    if (hop == null) {
      for (final a in plan.next) {
        _out(inside, a, ended: over);
      }
    } else {
      final w = retry.sent(hop, inside, plan.next, plan.later, plan.resort, shortFrom(hexFrom(code)), open: plan.open, ended: over);
      retry.watch(_out(Forwarder.buildDetour(plan.next, inside), hop, ended: over), hop, w); // §11.3, fix B
      final also = resortNowLine(urgent, resortToo, hop, plan.resort, (c) => _k.stands(InternetAddress.fromRawAddress(c.address), c.port));
      if (also != null) { _out(inside, plan.resort!, ended: over); _k.report(also); } // D-127; §8.1 signed bundle request
    }
    // AFTER sending (S392 B-3): THE funnel of every `0x20`/`0x22`; the code prefix joins two logs (proposal M).
    _k.report('Step 3: ${plan.why} to ${plan.next.join(", ")}'
        '${hop == null ? "" : " (sent to $hop)"} '
        'under code ${shortFrom(hexFrom(code))} (${packet.length} B)');
    return true;
  }

  /// Step 3 of the ladder: [code] missing → the step is dropped. Returns whether a packet left (S459 L2-15b, §9.1).
  bool stepThree(Uint8List packet, List<CardAddress> next, Uint8List? code, {List<CardAddress> recipientAt = const [], bool urgent = false}) {
    if (code == null) {
      withoutCode++;
      _k.report('Neighbour step without code — not sent');
      return false;
    }
    return underCodeSendTo(code, next, packet, recipientAt: recipientAt, urgent: urgent);
  }

  /// Remember a sending from [from] to [to] that waits for a receipt under
  /// [code].
  void shipmentRemember(Uint8List code, Shipment s, Address to, Address from) {
    _open.removeWhere((_, l) => (l..removeWhere((e) => e.s.finished)).isEmpty);
    final e = (s: s, to: to, from: from);
    _open.putIfAbsent(hexFrom(code), () => []).add(e);
    // S466 L-A-1 (§8.1): named here, code not held — the 0x21 of the own forwarder step 3; the entry stays listed.
    if (!namedNotHeld(s, held: table.who(code) != null, self: (a) => ownTarget(_k, a))) return;
    _k.report('Step 3: code ${shortFrom(hexFrom(code))} named this node, not registered here — as a 0x21, waiting '
        '${routeLossWindow.inMilliseconds} ms for a receipt (§8.1 "Losing the way")');
    routeLossWindowStart([e], routeLossWindow, _clocks, (t, f) => namedNotHeldSearch(this, searched, whereAreYou, t, f));
  }

  // ── Reception ───────────────────────────────────────────────────────

  void _onTarget(Uint8List content, InternetAddress from, int fromPort) {
    if (content.isEmpty || kinds.isForward(content[0])) {
      _k.report('under own code: empty or nested content — discarded');
      return;
    }
    // Forwarded: `from` is the neighbour, not the sender. Fed as having come
    // by step 3 — its acknowledgement goes back the same way (§9.2).
    _k.feed(content, from, fromPort, withoutReturnRoute: true, underCode: true);
  }

  /// A `0x23` under an own code (§8.1). The content is NOT a
  /// message — it therefore does not go through [Node.feed] but
  /// to the mailboxes that hold `K_AB`.
  void _onSuchTarget(Uint8List code, Uint8List content) {
    final onto = whereAreYouAccept(code, content);
    _k.report('0x23 under own code ${shortFrom(hexFrom(code))} '
        '(${content.length} B): '
        '${onto ? "fixed neighbour of the sender adopted — registering anew" : "seal does "
            "not open — discarded"}');
    // EDGE (§8.1, S398 N-1c): the sender found no fixed neighbour holding
    // this code — a registration was lost (e.g. the neighbour restarted
    // after its 0x25). The whole list anew to every fixed neighbour; a `0x23` comes at
    // most once an hour per contact, and only a sealed one gets here.
    if (onto) newRegister();
  }

  // ── Route loss ──────────────────────────────────────────────────────

  void _onUnknown(Uint8List code) {
    final l = _open.remove(hexFrom(code));
    final open = l?.where((e) => !e.s.finished && !e.s.target.signal).toList() ?? const []; // §8.1: a call signal starts no 0x23
    if (open.isEmpty) {
      _k.report('0x21 for code ${shortFrom(hexFrom(code))} without open send — '
          'only noted (a call signal starts no 0x23, §8.1)');
      return;
    }
    _k.report('0x21: the neighbour of ${shortFrom(hexFrom(open.first.to.identifier))} does not '
        'know the code — waiting ${routeLossWindow.inMilliseconds} ms for a receipt');
    // §8.1 "Losing the way": no step is sent again — steps 1 and 4 are
    // already under way (§7.1); after the window ONE `0x23`.
    routeLossWindowStart(open, routeLossWindow, _clocks, whereAreYou);
  }

  /// ONE `0x23` to all neighbours — at most one per contact per [kSuchInterval]. `true` if it went out.
  bool whereAreYou(Address to, Address from) => whereAreYouUnder(
      hexFrom(to.identifier), () => codeFor(to, from)?.code, () => whereAreYouContent(to, from));

  /// [whereAreYou] by identifier [who] (hex), code and content built only past the bound — also for a restored pair
  /// that has no address yet (§13.2.1, D-203, `mailbox_recovery_plea_search.dart`).
  bool whereAreYouUnder(String who, Uint8List? Function() codeOf, Uint8List? Function() contentOf) {
    final last = searched[who];
    final t = now();
    if (last != null && t.difference(last) < kSuchInterval) {
      _k.report('0x23 to ${shortFrom(who)} throttled (one per hour)');
      return false;
    }
    final code = codeOf();
    final content = contentOf();
    if (code == null || content == null || content.length > kSuchContentAtMost) {
      _k.report('0x23 to ${shortFrom(who)} not possible (${code == null ? "no code" : "no or too large content"})');
      return false;
    }
    searched[who] = t;
    final packet = Forwarder.buildWhereAreYou(code: code, content: content);
    final all = _k.neighbourhood.asEntries;
    for (final n in all) {
      _out(packet, CardAddress(Uint8List.fromList(n.address.rawAddress), n.port));
    }
    searchSent += all.length;
    _k.report('0x23 to ${shortFrom(who)}: ${all.length} packet(s)');
    return true;
  }

  /// [f] once after [routeLossWindow] (§8.1 "Losing the way"); stopping the node cancels it (D-203).
  void afterRouteLossWindow(void Function() f) {
    late final Timer clock;
    clock = Timer(routeLossWindow, () { _clocks.remove(clock); f(); });
    _clocks.add(clock);
  }

  void stop() {
    registration.stop(); retry.stop();
    _day.stop();
    for (final u in _clocks) {
      u.cancel();
    }
    _clocks.clear();
  }
}
