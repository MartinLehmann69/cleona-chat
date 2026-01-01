import 'dart:async';
import 'dart:io' show InternetAddress;
import 'dart:typed_data';

import 'package:mycelium/acknowledgement_mark.dart';
import 'package:mycelium/card.dart';
import 'package:mycelium/ladder_target.dart';
import 'package:mycelium/silence.dart';
import 'package:mycelium/split_flow.dart' show endMarkAnswers;
import 'package:mycelium/trace.dart' show traceOn, packetDescribe, packetId, hexShort;

/// [Target] lies next door (line budget, S398); re-exported here, so that no
/// caller needs two imports.
export 'package:mycelium/ladder_target.dart';

/// The ladder — the routes to the counterpart (V4.2 §3.4, §7.1; D-3, D-44).
///
/// > Steps are attempted **together**, never one after the other: steps 1
/// > and 3 leave at once; step 4 leaves as soon as its proof of work (§8.2)
/// > is ready. A step is never paused, resumed or repeated; only the
/// > acknowledgement ends a sending.
///
/// That is the whole behaviour, and this file holds no clock. Until S399 it
/// held three: an offset per step (10 ms, 300 ms), a probation period for
/// the route that carried last (500 ms) and a silence deadline (2 s) after
/// which steps a "sign of life" had paused were resumed. Each of them was
/// the repair of the one before, and together they lost and delayed
/// messages (S398 L-1, OP-32, N-1; `berichte/S398-ENTWURF-ZUSTELLWEG.md`).
/// The proof of work is step 4's natural offset: whoever acknowledges before
/// it is ready costs no deposit.
///
/// **One exception, the call invitation while it rings** (§17.2, D-44
/// addendum 11.11.2026): its step 3 is sent again until the callee
/// acknowledges it, at most three times, on the answer wait of
/// [kInvitationFirstWait] doubled after every sending ([Silence.ask]
/// `doubling`). The repeat is the caller's because only the caller can notice
/// that nothing comes back: a forwarder reports no lost hand-on (§8.1), and a
/// signal has no step 4 (S418 34.T03, `berichte/S420-VORLAGEN-G1-NETZ.md`).
///
/// This file knows no network. It gets a function for every step and calls
/// each applicable one exactly once, inside [Ladder.send].
///
/// **D-4:** a message goes via steps 1, 3 and 4. Step 2 stays for the own
/// address (0x40/0x41) and the knock for calls; the ladder never plans it.
/// The value stays because an INCOMING packet can still come via it.
enum LadderStep {
  /// LAN address from the card; without it the search call in the own segment.
  lan,

  /// The public address — since D-4 only as an incoming step.
  public,

  /// Via a neighbour that both reach, by code (§8.1).
  neighbour,

  /// Deposit in the post box (§8.2).
  postBox,

  /// No network: the recipient is another identity of THIS node (§4.5.1
  /// "one daemon, one port, all identities at once"). The packet goes to
  /// the node's own receive side and nowhere else — the way a mail server
  /// hands mail for a local mailbox over without a connection, and an IP
  /// stack carries a packet to its own address over loopback. Over the
  /// network it could not arrive (B-19: the shell cannot carry a packet to
  /// its own address), and through a foreign neighbour or post box it would
  /// show that node two identities of this one in touch (S407 B-22).
  local,
}

/// A running sending. It ends at the acknowledgement or when the caller
/// gives up — never by itself.
class Shipment {
  final Uint8List packet;
  final Target target;
  final void Function(String)? _report;
  final List<LadderStep> _started = [];
  LadderStep? _winner;
  bool _finished = false;
  bool? _placed = false;

  Shipment._(this.packet, this.target, this._report);

  /// Completes when the sending has ended — the answer step 1 waits for.
  final Completer<void> _done = Completer<void>();

  Completer<bool>? _stepOne;

  /// Only for a step 1 that expects an answer ([Ladder.send] `answered`,
  /// `answeredByEndMark`), else `null`: completes `true` when step 1 and its
  /// repeats stayed without an answer (§11.3a "failed"), `false` when it was
  /// answered or the sending ended first. The layer above learns one of the
  /// two (§11.3a "answered, or failed").
  Future<bool>? get stepOneFailed => _stepOne?.future;

  /// The placing of step 4 (§8.2 "placing ends"): `null` while it runs,
  /// `true` once two holders acknowledged (the second `0x31`), `false` when
  /// it ended without that — or when step 4 left nothing at all.
  bool? get placed => _placed;

  /// Called once when the placing of step 4 has ended, with [placed].
  void Function(bool placed)? onPlacingEnd;

  void _placing(Future<bool>? run) {
    if (run == null) return;
    _placed = null;
    run.then((placed) {
      _placed = placed;
      onPlacingEnd?.call(placed);
    });
  }

  /// Which steps sent, in order — each at most once.
  List<LadderStep> get started => List.unmodifiable(_started);

  /// The step the acknowledgement came by, as far as the caller knows it.
  LadderStep? get winner => _winner;

  /// Whether the sending has ended. Step 4 asks this once its proof of work
  /// is ready: an ended sending deposits nothing (§7.1: a proof of work
  /// still running and a deposit not yet sent are dropped).
  bool get finished => _finished;
  bool _over() => _finished;
  /// [finished] as the ONE object every step hands on: it carries `acknowledgement_mark.dart`.
  late final bool Function() ended = _over;

  /// The one stamping place of the node ([Silence.answeredBy]) — set by
  /// [Ladder.send].
  Silence? _silence;

  /// The acknowledgement is there (§9.2) — the one event that ends a
  /// sending. Nothing further is sent. [from]: the address the answer
  /// arrived from (`null`: a post box, or unknown). When it is the step-1
  /// address this sending went to, the answer came by step 1 and stamps that
  /// address (§11.8.4, S407-LB-P1 O-2); by any other way it stamps nothing
  /// here. Returns whether it stamped.
  bool acknowledged({LadderStep? via, CardAddress? from}) {
    if (_finished) return false;
    _finished = true;
    _done.complete();
    final lan = target.lan;
    final direct = from != null &&
        lan != null &&
        _started.contains(LadderStep.lan) &&
        from.equal(lan);
    if (direct) {
      via ??= LadderStep.lan;
      _silence?.answeredBy(
          InternetAddress.fromRawAddress(Uint8List.fromList(lan.address)),
          lan.port);
    }
    _winner = via;
    _report?.call('delivered${via == null ? "" : " via ${via.name}"}'
        '${traceOn ? " — TRACE ladder ${packetId(packet)} acknowledged" : ""}');
    return direct;
  }

  /// The caller gives up (§9.3: the application decides).
  void giveUp([String how = 'given up']) {
    if (_finished) return;
    _finished = true;
    _done.complete();
    _report?.call('$how${traceOn ? " — TRACE ladder ${packetId(packet)} given up" : ""}');
  }

  /// This sending carries the message of [first] once more (§9.3): whatever
  /// ends [first] ends it too (§7.1).
  void endsWith(Shipment first) => first._done.future.then((_) => giveUp('ended with the sending it repeats (§7.1)'));

  /// [action] returns whether a packet left. Only then does the step count
  /// in [started] (S459 L2-15b, §9.1 "A message that no way has carried yet
  /// is `resting`, not `in transit`"): until S459 the step was entered
  /// BEFORE its action, and a step 3 that sent nothing (the sender itself
  /// the only named neighbour without the code, §8.1) put the message
  /// `in transit` although no packet had left this node.
  void _send(LadderStep s, bool Function() action) {
    _report?.call('Step ${s.name} dispatched');
    // S405 (proposal D): which packet goes where on this step.
    if (traceOn) {
      _report?.call('TRACE ladder step ${s.name}: ${packetDescribe(packet)} ${switch (s) {
          LadderStep.lan => 'to ${target.lan}',
          LadderStep.neighbour => 'to the recipient\'s neighbour ${target.neighbour} under code '
              '${target.code == null ? "-" : hexShort(target.code!)}'
              '${target.neighbours.isEmpty ? "" : ", named ${target.neighbours.join(", ")}"}',
          LadderStep.postBox => 'into the post box${target.boxValue == null ? " under the day value" : " under the invitation value"}',
          LadderStep.public => 'to ${target.public}',
          LadderStep.local => 'to another identity of this node',
        }}');
    }
    if (action()) {
      _started.add(s);
    } else {
      _report?.call('Step ${s.name}: no packet left this node — not counted '
          'as carried (§9.1)');
    }
  }
}

/// The sending of a packet, by the packet OBJECT (not its bytes): an acceptance also leaves under its reply code,
/// beside the ladder — AFTER the ladder took it (`first_contact_invitation.dart`), or nothing is known here.
final Expando<Shipment> _sendingOf = Expando('sending');

/// Whether the sending [packet] belongs to NOW has ended (§7.1) — acknowledged or given up (§9.3); always `false`
/// for a packet no ladder sent. Bound at the call: a later sending of the same object does not change the answer.
bool Function() endedOf(Uint8List packet) => _sendingOf[packet]?.ended ?? () => false;

/// The first answer wait of a call invitation on step 3 (§17.2): T1 = 500 ms,
/// the round-trip estimate SIP starts its INVITE retransmission timer with
/// (RFC 3261 §17.1.1.1 "T1 … 500 ms", §17.1.1.2 "Timer A … initially set to
/// T1", doubled at every retransmission). With [kRepeatsAtMost] = 3 the
/// repeats leave 0.5 s, 1.5 s and 3.5 s after the first sending.
const Duration kInvitationFirstWait = Duration(milliseconds: 500);

/// Step 1. [ended] as in [DepositSend]: the packet may still wait behind
/// another to the same address (§11.3); when its turn comes and the sending
/// has ended, it does not leave (§7.1, S473 TS-1).
typedef StepsSend = FutureOr<Object?> Function(
    Uint8List packet, CardAddress destination, bool Function() ended);

/// [target] is the whole [Target] of the shipment — the neighbour step needs the
/// code from it ([Target.code]). Returns whether a packet left this node
/// (S459 L2-15b, §9.1): `false` when step 3 found nobody to send to.
typedef NeighbourSend = bool Function(
    Uint8List packet, CardAddress destination, Target target);

/// Step 4 gets the whole [Target] (the identifier, and for a line join's
/// request the invitation value, OP-20) and [ended]: it asks this when its
/// proof of work is ready and leaves nothing when the sending has ended.
/// It returns its placing: `true` once two holders acknowledged, `false`
/// when it ended without that (§8.2 "placing ends"); `null` if it left
/// nothing at all. The future does not throw.
typedef DepositSend = Future<bool>? Function(
    Uint8List packet, Target target, bool Function() ended);

/// Searches the peer with this identifier (32 B) in the own segment.
typedef Search = void Function(Uint8List identifier);

class Ladder {
  final StepsSend direct;
  final NeighbourSend viaNeighbour;
  final DepositSend inPostBox;
  final Search? search;
  final void Function(String)? report;

  /// The local step ([LadderStep.local]): hands a packet to the node's own
  /// receive side. Without it a local sending has nowhere to go.
  final void Function(Uint8List packet)? here;

  /// Whether this node holds a socket for the address family of [a] (§11.1,
  /// S394 V1). Step 1 to another family does not apply — it is not tried.
  final bool Function(CardAddress a) speaks;

  Ladder({
    required this.direct,
    required this.viaNeighbour,
    required this.inPostBox,
    this.search,
    this.report,
    this.here,
    bool Function(CardAddress a)? speaks,
    Silence? silence,
  })  : speaks = speaks ?? ((_) => true),
        silence = silence ?? Silence();

  /// Where step 1 of a sending that waits for its acknowledgement is
  /// repeated and given up (§11.3a), and step 3 of a call invitation
  /// (§17.2) — the node's.
  final Silence silence;

  /// Sends [packet] off: every applicable step, now, once (§7.1).
  ///
  /// Which steps apply is said by the [target] alone: step 1 with a LAN
  /// address this node can speak to, step 3 with a neighbour AND a code
  /// (without the code the recipient's neighbour cannot assign anything,
  /// §8.1), step 4 where [Target.stepFour] (never for a signal, §17.2). Order inside this call:
  /// 1, 3, 4 — step 4 only starts its proof of work here.
  ///
  /// [answered]: the sending waits for its acknowledgement (§9.2) — its step 1
  /// is a packet that expects an answer and is repeated as §11.3a says until
  /// the acknowledgement ends the sending. A receipt or an amendment expects
  /// nothing and leaves once. With [Target.callInvitation] its step 3 is
  /// repeated too ([_invitationOnStepThree], §17.2).
  ///
  /// [answeredByEndMark]: step 1 is a packet that expects an answer which
  /// may come long after it arrived — the request (2) of a QR/NFC join waits
  /// for the user's decision (§15.1). Its answer on the transport is the
  /// recipient's end mark: it holds the transmission whole (§11.3). Without
  /// one the request is repeated as §11.3a says (§15.1 "a lost packet is
  /// re-sent"); until S407-FLAKERCA it left once, and its loss let the
  /// join wait without end and without a line.
  ///
  /// [local]: the recipient is another identity of this node — then the
  /// local step is the only one (§4.5.1); [target] is not asked.
  Shipment send(Uint8List packet, Target target,
      {bool answered = false, bool answeredByEndMark = false, bool local = false}) {
    final s = Shipment._(packet, target, report).._silence = silence;
    _sendingOf[packet] = s;
    acknowledgementCarry(packet, s.ended);
    if (local && here != null) {
      s._send(LadderStep.local, () {
        here!(packet);
        return true;
      });
      return s;
    }
    final lan = target.lan;
    if (lan != null && speaks(lan)) {
      s._send(LadderStep.lan, () {
        if (!answered && !answeredByEndMark) {
          direct(packet, lan, s.ended);
          return true;
        }
        final whole = Completer<void>(); // the end mark ([answeredByEndMark])
        final failed = s._stepOne = Completer<bool>();
        unawaited(silence.ask(answered ? s._done.future : whole.future,
            to: InternetAddress.fromRawAddress(Uint8List.fromList(lan.address)),
            port: lan.port,
            send: answered
                ? (_, __) => direct(packet, lan, s.ended)
                : (_, __) => endMarkAnswers(direct(packet, lan, s.ended), whole),
            others: false,
            cancelled: () => s._finished,
            what: 'step 1')
            .then((at) => failed.complete(at == null && !s._finished)));
        return true;
      });
    } else if (target.identifier case final identifier? when target.noAddress) {
      // No address at all — then, and ONLY then, the search call for the
      // peer's identifier (call D, S385; §7.2). A stale address still counts
      // as a way: it produces no answer, and the other steps carry.
      search?.call(identifier);
    }
    final neighbour = target.neighbour;
    if (neighbour != null && target.code != null) {
      s._send(LadderStep.neighbour, () {
        // S459 L2-15b (§9.1): counted only when step 3 sent a packet.
        if (!(answered && target.signal && target.callInvitation)) {
          return viaNeighbour(packet, neighbour, target);
        }
        _invitationOnStepThree(s, neighbour);
        return true; // a signal: never in a history, its repeats are §17.2's
      });
    }
    if (target.stepFour) {
      // The post box step counts as begun (§8.2), as before; that it is no
      // evidence of carrying is `mailbox_outbound.dart`'s rule.
      s._send(LadderStep.postBox, () {
        s._placing(inPostBox(packet, target, s.ended));
        return true;
      });
    }
    if (target.empty) {
      report?.call(target.signal
          ? 'no route known — a signal has no post box (§17.2): not carried'
          : 'no route known — only the post box remains');
    }
    return s;
  }

  /// Step 3 of a call invitation (§17.2): "the caller sends the invitation
  /// again on step 3, at most three times (0.5 s, 1.5 s and 3.5 s after the
  /// first sending, as SIP, RFC 3261 §17.1.1.2), until the callee
  /// acknowledges it or the call stops ringing; each repeat plans its first
  /// hop anew." The answer awaited is the callee's acknowledgement (§9.2),
  /// which ends the shipment ([Shipment.acknowledged]); the call stopping to
  /// ring gives it up ([Shipment.giveUp], `MailboxSignal.signalEnd`) — both
  /// complete `_done` and stop the repeats.
  ///
  /// Every sending calls [viaNeighbour] anew, so the node picks its first hop
  /// from its neighbourhood as it stands then (`code_send.dart`). The silence
  /// of a repeat is no evidence about any neighbour (`evidence: false`): the
  /// answer comes from the callee behind two forwarders, and §11.3a judges
  /// the neighbour asked, not the way behind it. The same envelope leaves
  /// again — no new format; the callee drops the copy (`mailbox_inbound.dart`
  /// "SECOND COPY") and acknowledges it anew.
  void _invitationOnStepThree(Shipment s, CardAddress neighbour) {
    var sendings = 0;
    unawaited(silence.ask(s._done.future,
        to: InternetAddress.fromRawAddress(Uint8List.fromList(neighbour.address)),
        port: neighbour.port,
        send: (_, __) {
          if (sendings++ > 0) {
            report?.call('Step neighbour: call invitation sent again '
                '($sendings of ${1 + kRepeatsAtMost}) — no acknowledgement from the callee yet (§17.2)'
                '${traceOn ? " — TRACE ladder ${packetId(s.packet)} repeat" : ""}');
          }
          viaNeighbour(s.packet, neighbour, s.target);
          return null;
        },
        wait: kInvitationFirstWait,
        doubling: true,
        others: false,
        evidence: false,
        cancelled: () => s._finished,
        what: 'call invitation on step 3'));
  }
}
