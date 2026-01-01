/// The sender role of the post box: placing an own packet with holders
/// (V4.2 §8.2) — send `0x30`, count the receipts `0x31`, take a refusal
/// `0x37` as an answer.
///
/// Split off from `post_box_deposit.dart` (S407-VB20, line budget); the cut
/// follows WHO processes a packet, as for the holder
/// (`post_box_holder.dart`) and the collector (`post_box_collect.dart`).
/// [PostBoxDeposit] holds all three and dispatches the packets.
///
/// **Events, not clocks** (§8.2, D-44): placing ends at the second `0x31`,
/// or not placed when the transmission to every holder has ended without
/// it — never on a deadline. Every `0x30` is a request of the transport
/// ([Silence], §11.3a), which repeats it and gives up; nothing here repeats,
/// counts or times anything.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/acknowledgement_mark.dart';
import 'package:mycelium/post_box_disk.dart' show kIdLength, kValueLength;
import 'package:mycelium/post_box_holder.dart'
    show Neighbour, Send, kNodeIdentifierLength;
import 'package:mycelium/post_box_log.dart'
    show ackNoted, depositOutcome, holdersNamed;
import 'package:mycelium/post_box_proof.dart' show kRequestIdLength;
import 'package:mycelium/post_box_proof_of_work.dart';
import 'package:mycelium/post_box_runs.dart';
import 'package:mycelium/post_box_way.dart';
import 'package:mycelium/silence.dart';
import 'package:mycelium/split.dart' show endedAfter, kRestPeriod;
import 'package:mycelium/kinds.dart' as kinds;

class PostBoxPlacing {
  final Send send;
  final Silence silence;

  /// An asked holder has answered with its node identifier (hex) — see
  /// `PostBoxDeposit.onNode`.
  final void Function(InternetAddress from, int port, String node)? onNode;
  final void Function(String)? report;

  /// The bound of the own running deposits — [kDepositsAtMost].
  final int atMost;

  /// This node's identifier (hex), as its own holder names it in a receipt.
  /// A sender that holds its own post (S407-VB20) counts that receipt as
  /// one node, but tells [onNode] nothing: the own node is no neighbour.
  final String ownNode;

  PostBoxPlacing(
      {required this.send,
      required this.silence,
      required this.atMost,
      required this.ownNode,
      this.onNode,
      this.report});

  /// Own running deposits, by id (hex), oldest first. At most [atMost]
  /// (§20.2): beyond it the oldest ends with the receipts it has, without
  /// counting a use. A run leaves when every holder has acknowledged or its
  /// transmission has ended; only a [send] without flow (probes) gives no
  /// end, and such a run stays until its receipts or the cap.
  final Map<String, DepositRun> _deposits = {};

  int get runs => _deposits.length;

  /// The holders the running deposits asked (D73B-2, `post_box_deposit.dart`).
  Iterable<Neighbour> get askedHolders =>
      [for (final h in _deposits.values) ...h.asked];

  /// The node stops: every own run ends with what it has.
  void close() {
    for (final h in _deposits.values) {
      h
        ..release()
        ..complete();
    }
    _deposits.clear();
  }

  /// How a run sends its `0x30` to one holder — kept per run so that a
  /// holder that gives way can hand the same packet to the next ([_giveWay]).
  final Expando<void Function(Neighbour n, {bool last})> _ask = Expando('ask');

  /// Which way a packet takes (§8.2) — set by the node (`node_split.dart`).
  /// Without it only [BoxWay.own] is possible.
  PostBoxWay? ways;

  /// Brings [packet] to the holder [n]: through one hop after the other,
  /// directly when none is left that relays (§8.2 "Last resort"). A hop that
  /// says the holder is silent gives way to the next hop as well, but forces
  /// no direct way: that holder has ended, and is asked directly only when
  /// the run would end not placed ([_settle]).
  Future<void> _reach(DepositRun h, Neighbour n, Uint8List packet,
      bool Function() over, Future<void> Function(Neighbour n) directly) async {
    final k = neighbourKey(n), w = ways;
    if (w == null || w.directBy(h.way, n)) return directly(n);
    final answer = h.answers[k] = Completer<void>();
    while (!over()) {
      final hop = h.nextHop(
          n, (x) => w.nodeOf(x) != w.nodeOf(n) && w.reaches(x, n));
      if (hop == null) break;
      final hopKey = neighbourKey(hop);
      (h.tried[k] ??= {}).add(hopKey);
      report?.call('box way: deposit ${h.valueShort} to $k via $hopKey (0x26)');
      switch (await w.through(hop, n, packet, answer.future)) {
        case HopEnd.answered:
          return;
        case HopEnd.noAnswer:
          h.notReached.add(k);
        case HopEnd.silent:
          h.hops.remove(hopKey);
          // Two receipts through what is now the only hop may count.
          if (h.placedNow) _placed(h);
      }
    }
    if (over() || h.notReached.contains(k)) return;
    report?.call('box way: LAST RESORT deposit ${h.valueShort} to $k directly '
        '— no hop reaches it; it sees both ends (§8.2)');
    return directly(n);
  }

  /// Placed at the second `0x31` (§8.2).
  void _placed(DepositRun h) {
    if (h.placed != null) return;
    final ways = h.via.values.toSet();
    if (ways.length == 1 && !ways.contains(kDirectWay)) {
      report?.call('deposit under ${h.valueShort}: both receipts through the '
          'one hop ${ways.single} — it could feign them (§8.2)');
    }
    h.complete();
  }

  /// Every holder of [run] has ended. Not placed, and a hop reported some of
  /// them silent: those are asked directly, once — a hop reaches less than
  /// this device may, and delivery does not depend on one (§8.2, §3.1).
  void _settle(String idHex, DepositRun run, bool Function() over) {
    if (!run.finished) return;
    final again = [
      if (!over())
        for (final n in run.asked)
          if (run.notReached.remove(neighbourKey(n)) &&
              !run.acknowledged.containsKey(neighbourKey(n)))
            n
    ];
    // Two receipts through one hop although there is another, and nobody left
    // to give way to: one of the two is asked for its receipt itself.
    if (again.isEmpty && !over() && run.node >= 2 && !run.placedNow) {
      again.addAll(run.asked
          .where((n) => !run.direct.contains(neighbourKey(n)))
          .take(1));
    }
    final one = _ask[run];
    if (again.isEmpty || one == null) return _depositEnd(idHex);
    for (final n in again) {
      run.ended.remove(neighbourKey(n));
      run.acknowledged.remove(neighbourKey(n));
      run.via.remove(neighbourKey(n));
    }
    report?.call('box way: LAST RESORT deposit ${run.valueShort} directly to '
        '${holdersNamed(again)} — no hop got an answer; they see both ends (§8.2)');
    for (final n in again) {
      one(n, last: true);
    }
  }

  /// See `PostBoxDeposit.deposit`. [reserve]: the candidates after
  /// [withWhom], in their order (§8.2 "gives way to the next holder").
  Future<(bool done, int acknowledged)> deposit({
    required Uint8List content,
    required Uint8List underValue,
    required List<Neighbour> withWhom,
    required BoxWay way,
    List<Neighbour> reserve = const [],
    bool Function()? ended,
    Uint8List? sending,
  }) {
    if (ways == null && way.kind != BoxWayKind.own) {
      throw StateError('a deposit for another person without a way to a hop (§8.2)');
    }
    final id = depositId(underValue, sending ?? content, kIdLength);
    final idHex = asHex(id);
    // The same packet still being placed (B-18): the new run replaces it,
    // as a new sending of the same packet replaces the previous one.
    _deposits.remove(idHex)?..release()..complete();
    final h = DepositRun(way);
    _deposits[idHex] = h;
    while (_deposits.length > atMost) {
      final old = _deposits.remove(_deposits.keys.first)!
        ..release()
        ..complete();
      report?.call('deposit under ${old.valueShort}: more than '
          '$atMost runs — the oldest ends with ${old.node} receipt(s)');
    }
    if (withWhom.isEmpty) {
      _depositEnd(idHex); // nobody there: nothing to compute
      return h.result.future;
    }
    // Compute (F3), then send. A failure ends (false, 0), never an error in
    // an `unawaited`.
    unawaited(() async {
      try {
        final pow = Stopwatch()..start();
        final proofOfWork =
            await depositProofOfWork(id, underValue, content, report: report);
        // S451 RCA round 2 measurement (R2-4/R2-5), log only. Deliberately
        // not starting with "deposit": smokes count those lines as sent.
        report?.call('proof of work for deposit ${idHex.substring(0, 8)} in '
            '${pow.elapsedMilliseconds} ms');
        if (!identical(_deposits[idHex], h)) return; // replaced meanwhile
        if (ended?.call() ?? false) {
          report?.call('deposit dropped — acknowledged before its proof of work (§7.1)');
          _depositEnd(idHex);
          return;
        }
        // Two late receipts of the sending this one replaced (same id, S411):
        // both holders hold it, there is nothing left to leave.
        if (h.placed != null) {
          _depositEnd(idHex);
          return;
        }
        final packet = (BytesBuilder()
              ..addByte(kinds.kDeposit)
              ..add(id)
              ..add(underValue)
              ..add(proofOfWork)
              ..add(content))
            .toBytes();
        acknowledgementCarry(ended, packet);
        // The run state stands BEFORE dispatch: a receipt that arrives while
        // still in the send loop would otherwise find an empty list of the
        // asked and end the run.
        h
          ..asked = List.of(withWhom)
          ..reserve.addAll(reserve)
          ..sentAt = DateTime.now()
          ..value = asHex(underValue)
          ..valueShort = asHex(underValue).substring(0, 8);
        // Placed at the second `0x31` (§8.2), or the sending was
        // acknowledged (§7.1): nothing more is asked, and nobody gives way.
        bool over() =>
            !identical(_deposits[idHex], h) ||
            h.placed != null ||
            (ended?.call() ?? false);
        Future<void> directly(Neighbour n) {
          final answer = Completer<void>();
          h.direct.add(neighbourKey(n));
          way.onDirect?.call();
          return silence.ask(answer.future,
              to: n.$1,
              port: n.$2,
              send: (a, p) {
                h.direct.add('${a.address}:$p');
                h.answers['${a.address}:$p'] = answer;
                return send(packet, (a, p));
              },
              wait: endedAfter(kRestPeriod),
              cancelled: over,
              what: 'deposit 0x30');
        }

        void one(Neighbour n, {bool last = false}) =>
            unawaited((last ? directly(n) : _reach(h, n, packet, over, directly))
                .then((_) => _transmissionEnded(idHex, h, n, over)));

        _ask[h] = one;
        // §8.2 "A holder does not learn the sender": the hops of this packet
        // — asked now if they were not since the last edge.
        final w = ways;
        if (w != null) {
          h.hopsTake(await w.hops(way, withWhom), w.nodeOf);
          if (!identical(_deposits[idHex], h)) return; // replaced meanwhile
          if (over()) return _depositEnd(idHex);
        }
        if (way.kind != BoxWayKind.own) {
          report?.call('box way: deposit ${h.valueShort} — ${h.hops.length} '
              'hop(s): ${holdersNamed(h.hops.values.toList())}');
        }
        for (final n in withWhom) {
          one(n);
        }
      } on Object {
        if (identical(_deposits[idHex], h)) _depositEnd(idHex);
      }
    }());
    return h.result.future;
  }

  /// The request to [n] has ended: answered, or it and its repeats stayed
  /// without an answer at every address of that holder (§11.3a — the
  /// transport has declared what failed; nothing is counted here). The
  /// answer wait of a single part is [endedAfter] its leaving — 1.1 s, the
  /// rule of §11.3 for a sender without end mark or request.
  void _transmissionEnded(
      String idHex, DepositRun run, Neighbour n, bool Function() over) {
    // Ended, or replaced by the same packet sent again (B-18).
    if (!identical(_deposits[idHex], run)) return;
    final k = neighbourKey(n);
    run.ended.add(k);
    // Acknowledged, but both receipts through one hop (§8.2 "Two receipts,
    // two ways"): the next candidate takes the other.
    if (!run.acknowledged.containsKey(k) || run.node >= 2) _giveWay(run, n, over);
    _settle(idHex, run, over);
  }

  /// [n] ended without a receipt — failed (§11.3a) or refused (`0x37`): it
  /// gives way to the next candidate not asked yet (§8.2 "once failed,
  /// gives way to the next holder"), while the run is not placed, the
  /// sending not acknowledged, and a candidate is left. The same packet, the
  /// same proof of work; the replacement is one more request of the
  /// transport — nothing here repeats or times anything.
  void _giveWay(DepositRun run, Neighbour n, bool Function() over) {
    final one = _ask[run];
    if (one == null || over()) return;
    final next = run.giveWay();
    if (next == null) return;
    final acked = run.acknowledged.containsKey(neighbourKey(n));
    report?.call('deposit under ${run.valueShort}: ${neighbourKey(n)} ended '
        '${acked ? 'with the second receipt through one hop' : 'without a receipt'}'
        ' — gives way to ${neighbourKey(next)} '
        '(${run.reserve.length} candidate(s) left)');
    one(next);
  }

  /// The run has ended: every holder acknowledged or its transmission
  /// ended (or there was nobody to ask, or nothing was sent).
  void _depositEnd(String idHex) {
    final h = _deposits.remove(idHex);
    if (h == null) return;
    h
      ..release()
      ..complete();
    if (h.sentAt != null) report?.call(depositOutcome(h, h.valueShort));
  }

  /// A `0x31`: `true` when it acknowledges an own running deposit (or is
  /// too short to be anything); `false` — it is the delete receipt of a
  /// collector for an entry this node holds (0x31 carries both roles,
  /// distinguished only by the id).
  ///
  /// [hop]: the receipt came through it, as `0x27`. A receipt counts only the
  /// way the packet went: straight from a holder that was asked directly.
  bool acknowledged(Uint8List packet, Neighbour from, {Neighbour? hop}) {
    if (packet.length < 1 + kIdLength) return true;
    final idHex = asHex(packet.sublist(1, 1 + kIdLength));
    final h = _deposits[idHex];
    if (h == null) return false;
    const at = 1 + kIdLength + kNodeIdentifierLength;
    if (packet.length != at + kRequestIdLength) return true;
    final node = asHex(packet.sublist(1 + kIdLength, at));
    final key = neighbourKey(from);
    if (hop == null && h.hops.isNotEmpty && !h.direct.contains(key)) return true;
    ackNoted(h, key); // log only (O2)
    h.acknowledged[key] = node;
    h.via[key] = hop == null ? kDirectWay : neighbourKey(hop);
    final answer = h.answers[key];
    // Asked directly: a late receipt through a hop does not end that request.
    final ends = hop == null || !h.direct.contains(key) || h.placedNow;
    if (ends && answer != null && !answer.isCompleted) answer.complete();
    // What a hop says a holder said names no node: it could be its own word.
    if (hop == null && node != ownNode) onNode?.call(from.$1, from.$2, node);
    if (h.placedNow) _placed(h);
    // Before `sentAt` a late receipt of a replaced sending counts, but the run
    // still computes its proof of work: nobody was asked yet, nothing ended.
    // Not placed yet: the end of this transmission decides ([_settle]).
    if (h.sentAt != null && h.finished && h.placed != null) _depositEnd(idHex);
    return true;
  }

  /// `0x37 | value | id` naming an own running deposit (§8.2): the asked
  /// holder answered and did not take it — the run ends for that holder
  /// without counting it mute (§11.3a: an answer is not silence). Any other
  /// `0x37` belongs to the collector (`false`).
  bool refused(Uint8List packet, Neighbour from) {
    const at = 1 + kValueLength;
    if (packet.length != at + kRequestIdLength) return false;
    final idHex = asHex(packet.sublist(at));
    final h = _deposits[idHex];
    final key = neighbourKey(from);
    if (h == null ||
        h.value != asHex(packet.sublist(1, at)) ||
        !h.asked.any((n) => neighbourKey(n) == key)) {
      return false;
    }
    h.refused.add(key);
    // An answer ends that holder's request (§11.3a): nothing is repeated.
    // Its end ([_transmissionEnded]) lets the next candidate in; only a
    // request that had ended already is settled here.
    final answer = h.answers[key];
    if (answer != null && !answer.isCompleted) {
      answer.complete();
      return true;
    }
    h.ended.add(key);
    if (h.finished) _depositEnd(idHex);
    return true;
  }
}
