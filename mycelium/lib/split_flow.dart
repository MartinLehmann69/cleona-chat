/// Flow per next hop (D-41 as amended by the delivery path A→B, S398/S399;
/// v4_2 §3.1, §11.3, §20.2, §20.3).
///
/// The splitter hands each next hop (address:port — the same key as the
/// shell's) at most ONE transmission of two or more parts at a time. The
/// next one starts on an edge, never on a tick:
///
/// * the recipient's **end mark** — an empty re-request, once per complete
///   transmission of two or more parts (§11.3) → [SendEnd.delivered];
/// * or, without end mark or request, 1.1 s (quiet period 300 ms + one
///   answer deadline 800 ms) after the last part → [SendEnd.unconfirmed].
///   The quiet clock exists only while a transmission runs, and it rests
///   while the shell still holds the hop's packets for a handshake: those
///   parts have not left yet;
/// * or the shell gives the hop up (no answer to the handshake) → the
///   running one, all waiting ones and every single part the shell held end
///   [SendEnd.unreachable], with one report; the ladder carries on its other
///   steps (§7.1).
///
/// **Ended for its flow is not forgotten** (§11.3 last row, D-90): one that
/// ended [SendEnd.unconfirmed] is kept, at most ONE per hop (the last), and
/// answers requests until its end mark, the hop giving up, or 30 s after it
/// began. Its caller's verdict stands; it moves no clock of the next one and
/// its end mark ends only itself; not in the bound of others (it holds up
/// nobody). Released at the next event of the flow — no clock of its own.
///
/// **Nothing is evicted** (§20.2). Single-part packets never wait. The
/// node's own transmissions wait without a bound: what the node has accepted
/// for sending (R-1) — messages in order, acknowledgements in order, and a
/// message before a waiting acknowledgement ([_queueMessage], owner S477
/// E-13): behind hundreds of them an invitation waited 17 s (S477 U-1). The
/// two take turns, so no acknowledgement waits for ever; the sender it is
/// for would repeat its step 1 and count the address as failed (§11.3a). An
/// acknowledgement for a message whose acknowledgement still waits does not
/// join the row: both end with that one. Others' transmissions — forwarding
/// (§8.1), a holder handing out (§8.2) — have a stated bound per target
/// ([kForeignWaitingPerHop], [kForeignWaitingBytesPerHop]); beyond it the
/// offer is refused at once ([SendEnd.refused]): the forwarder answers
/// `0x21`, the holder hands out later — an open refusal, never a silent loss.
///
/// **Withdrawn is not evicted** (§7.1, §9.3; S473 TS-1). A waiting one whose
/// sending has ended — acknowledged, or given up because a newer sending
/// replaced it — has nothing left to carry. It is asked at the moment it
/// would start ([Transmission.ended]), ends [SendEnd.withdrawn], and the
/// next one starts at once. One that has begun is never withdrawn.
///
/// **What it costs, named.** One packet (the end mark, 1200 B in the shell)
/// per transmission of two or more parts; one round trip per transmission
/// that waits behind another to the same hop. Nothing in idle.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/split_trace.dart'
    show traceSplitEnd, traceSplitKeptEnd, traceSplitWithdrawn;
import 'package:mycelium/transmission.dart';

export 'package:mycelium/transmission.dart';

/// Others' transmissions waiting for one next hop — count and bytes
/// (§20.2 row "others' transmissions waiting for their next hop").
///
/// set, not measured — v4_2 §20.2 [OPEN]. The values are those of the
/// withdrawn D-41 wording (S398 OP-33 B), sized there for a holder's full
/// hand-out of one value (100 × ≈ 7.9 KB) and two of the largest lane-1
/// transmissions (2 × 424 583 B); with the hand-out entry by entry a holder
/// itself puts at most one transmission per collector in this row.
const int kForeignWaitingPerHop = 128;
const int kForeignWaitingBytesPerHop = 1 << 20;

class _Row {
  Transmission? running;
  final Queue<Transmission> waiting = Queue();
  int foreignWaiting = 0;
  int foreignBytes = 0;
  Timer? quiet;

  /// Whether the own transmission that began last was a message placed before
  /// an acknowledgement ([Transmission.ahead]): then it is the
  /// acknowledgement's turn.
  bool ahead = false;

  /// The last transmission that ended unconfirmed, still answerable (D-90).
  Transmission? kept;

  /// Single parts the shell holds for this hop's handshake.
  final List<Completer<SendEnd>> held = [];
  bool get empty =>
      running == null && waiting.isEmpty && held.isEmpty && kept == null;
}

class SplitFlow {
  /// Puts all parts of a transmission on the route.
  final void Function(Transmission t) _start;

  /// Whether the shell still holds packets for this hop (handshake running).
  final bool Function(InternetAddress target, int targetPort) _held;
  final void Function(String) _report;
  final Duration quietAfter;
  final Duration dropAfter;
  final Map<String, _Row> _rows = {};

  /// Counters for probes and the network statistics (§25) — read only.
  int delivered = 0;
  int unconfirmed = 0;
  int refused = 0;
  int unreachable = 0;
  int withdrawn = 0;
  int acknowledgements = 0, joined = 0; // own ones handed over; of these: one for the same message waited

  SplitFlow(this._start, this._held, this._report,
      {required this.quietAfter, required this.dropAfter});

  /// Hops with a running transmission — the outgoing parts that wait for a
  /// re-request (§20.2 first row).
  int get running => _rows.values.where((r) => r.running != null).length;

  /// Waiting transmissions, all hops.
  int get waiting => _rows.values.fold(0, (a, r) => a + r.waiting.length);

  /// Hops whose last ended transmission is still held in memory (D-90) —
  /// for probes, read only.
  int get kept => _rows.values.where((r) => r.kept != null).length;
  Iterable<String> get hops => _rows.keys; // `split_same_link.dart` (S426 N6-2)

  /// Whether others' transmission of [bytes] to [target]:[port] is beyond
  /// the bound (§20.2): it would wait, and the row of others is full. The
  /// forwarder asks this before it hands a packet on (§8.1).
  bool refuses(InternetAddress target, int port, int bytes) {
    final row = _rows[hopKey(target, port)];
    if (row == null || row.running == null) return false; // starts at once
    return row.foreignWaiting + 1 > kForeignWaitingPerHop ||
        row.foreignBytes + bytes > kForeignWaitingBytesPerHop;
  }

  /// [ended]: whether the sending of these parts has ended — asked when a
  /// waiting one would start (see the head of this file) and when an own
  /// message looks for its place. [acknowledges], [same]: see [Transmission].
  Future<SendEnd> offer(List<Uint8List> parts, InternetAddress target, int port, int bytes,
      {bool foreign = false, bool Function()? ended, bool acknowledges = false, String? same}) {
    _sweep();
    if (foreign && refuses(target, port, bytes)) {
      refused++;
      _report('Split: others\' transmission of $bytes B to '
          '${hopKey(target, port)} refused — the bound per target is reached (§20.2)');
      return Future.value(SendEnd.refused);
    }
    final t = Transmission(parts, target, port, bytes, foreign,
        ended: ended, acknowledges: acknowledges && !foreign, same: foreign ? null : same);
    if (t.acknowledges) acknowledgements++;
    final row = _rows.putIfAbsent(t.hop, _Row.new);
    if (row.running == null) {
      _run(row, t);
      return t.end;
    }
    if (t.alreadyIn(row.waiting) case final w?) {
      joined++;
      return w.end;
    }
    foreign || t.acknowledges ? row.waiting.add(t) : _queueMessage(row, t);
    if (foreign) {
      row.foreignWaiting++;
      row.foreignBytes += bytes;
    }
    return t.end;
  }

  /// The own message [t] takes its place among what waits (§20.2): behind the
  /// last own message, there in place of the first acknowledgement — or of
  /// the second, when the own transmission before the first is itself a
  /// message placed so. The acknowledgements from there on move back by one
  /// of their places, the last to the end; without one [t] goes to the end.
  ///
  /// So between two messages placed ahead there is always an acknowledgement:
  /// one with n others before it lets at most n + 1 later messages pass.
  /// Others' transmissions keep their place exactly. One whose sending has
  /// ended will not begin ([_finish]) and counts for nothing here.
  void _queueMessage(_Row row, Transmission t) {
    final all = row.waiting.toList();
    final own = [
      for (var i = 0; i < all.length; i++)
        if (!all[i].foreign && !all[i].over) i
    ];
    final last = own.lastIndexWhere((i) => !all[i].acknowledges);
    final turn = last < 0 ? row.ahead : all[own[last]].ahead;
    final place = last + (turn ? 2 : 1); // behind [last] only acknowledgements
    if (place >= own.length) return row.waiting.add(t);
    t.ahead = true;
    var moving = t;
    for (final i in own.skip(place)) {
      final was = all[i];
      all[i] = moving;
      moving = was;
    }
    row.waiting
      ..clear()
      ..addAll(all)
      ..add(moving);
  }

  /// A single part the shell holds for [target]'s handshake: ends
  /// [SendEnd.sent] when the handshake completes, [SendEnd.unreachable]
  /// when the hop does not answer.
  Future<SendEnd> heldSingle(InternetAddress target, int port) {
    final c = Completer<SendEnd>();
    _rows.putIfAbsent(hopKey(target, port), _Row.new).held.add(c);
    return c.future;
  }

  /// The transmission to [hop] with [identifier] whose parts still answer a
  /// request: the running one, or the one kept after it ended (D-90).
  Transmission? answerableFor(String hop, Uint8List identifier) {
    final row = _rows[hop];
    if (row == null) return null;
    final t = row.running;
    if (t != null && t.isIdentifier(identifier)) return t;
    final k = _kept(hop, row);
    return k != null && k.isIdentifier(identifier) ? k : null;
  }

  /// A request for parts of [t] is answered — counted for its TRACE line.
  void asked(Transmission t) {
    if (identical(_rows[t.hop]?.running, t)) {
      t.requests++;
    } else {
      t.late++;
    }
    active(t);
  }

  /// Parts of [t] went to the shell (its start, or an answer to a request):
  /// the quiet clock starts anew — if [t] still runs. A kept one moves no
  /// clock: the flow has gone on to the next.
  void active(Transmission t) {
    t.lastOut = DateTime.now();
    final row = _rows[t.hop];
    if (row != null && identical(row.running, t)) _quiet(t.hop, row);
  }

  /// The end mark of [t] arrived: the running one is delivered and the next
  /// starts; a kept one is released and touches nothing else.
  void endMark(Transmission t) {
    final row = _rows[t.hop];
    if (row == null) return;
    t.arrivedWhole(); // an answer, also for a kept one (§11.3a, §11.8.4)
    if (identical(row.running, t)) return _finish(t.hop, row, SendEnd.delivered);
    if (identical(row.kept, t)) _release(t.hop, row, 'its end mark');
  }

  /// The shell's handshake with [hop] completed: what it held has left.
  void released(String hop) {
    final row = _rows[hop];
    if (row == null) return;
    for (final c in row.held) {
      c.complete(SendEnd.sent);
    }
    row.held.clear();
    final t = row.running;
    if (t != null) {
      _quiet(hop, row);
    } else if (row.empty) {
      _rows.remove(hop);
    }
  }

  /// The shell gave [hop] up: everything for it ends, with ONE report.
  void unreachableHop(String hop) {
    final row = _rows.remove(hop);
    if (row == null) return;
    row.quiet?.cancel();
    final k = row.kept;
    if (k != null) {
      row.kept = null;
      k.cut = true;
      traceSplitKeptEnd(_report, k, 'the hop not answering');
    }
    for (final c in row.held) {
      c.complete(SendEnd.unreachable);
    }
    final all = [if (row.running != null) row.running!, ...row.waiting];
    if (all.isEmpty && row.held.isEmpty) return;
    unreachable += all.length + row.held.length;
    for (final t in all) {
      t.cut = true;
      t.close(SendEnd.unreachable);
    }
    _report('Split: $hop does not answer — ${all.length} transmission(s), '
        '${all.fold<int>(0, (a, t) => a + t.bytes)} B and ${row.held.length} '
        'single part(s) unreachable; the other steps of the ladder keep running');
  }

  /// Ends everything without a report; the node stops. A begun send loop is
  /// not cut (R-1): the owner waits for it before (`Splitter.finish`).
  void close() {
    for (final row in _rows.values) {
      row.quiet?.cancel();
      row.kept?.cut = true;
      for (final t in [if (row.running != null) row.running!, ...row.waiting]) {
        t.close(SendEnd.unreachable);
      }
      for (final c in row.held) {
        c.complete(SendEnd.unreachable);
      }
    }
    _rows.clear();
  }

  void _run(_Row row, Transmission t) {
    row.running = t;
    if (!t.foreign) row.ahead = t.ahead;
    t.started = DateTime.now();
    _quiet(t.hop, row);
    _start(t);
  }

  void _quiet(String hop, _Row row) {
    row.quiet?.cancel();
    row.quiet = Timer(quietAfter, () {
      row.quiet = null;
      final t = row.running;
      if (t == null || !identical(_rows[hop], row)) return;
      final over = DateTime.now().difference(t.started) > dropAfter;
      if (!over && _held(t.target, t.targetPort)) {
        _quiet(hop, row); // not left yet: the handshake decides
        return;
      }
      if (over) t.cut = true;
      _finish(hop, row, SendEnd.unconfirmed);
    });
  }

  void _finish(String hop, _Row row, SendEnd how) {
    final t = row.running;
    if (t == null) return;
    _sweep(); // the transmission clock frees what is kept elsewhere (D-90)
    row.quiet?.cancel();
    row.quiet = null;
    row.running = null;
    if (how == SendEnd.delivered) {
      delivered++;
    } else {
      unconfirmed++;
      if (!t.cut) _keep(row, t); // still answerable until its 30 s (D-90)
    }
    traceSplitEnd(_report, t, how); // only when it was not clean (S412 D-1)
    t.close(how);
    while (row.waiting.isNotEmpty) {
      final next = row.waiting.removeFirst();
      if (next.foreign) {
        row.foreignWaiting--;
        row.foreignBytes -= next.bytes;
      }
      if (!next.over) return _run(row, next);
      withdrawn++; // its sending ended while it waited (§7.1): no part leaves
      traceSplitWithdrawn(_report, next);
      next.close(SendEnd.withdrawn);
    }
    if (row.empty) _rows.remove(hop);
  }

  /// [t] ended unconfirmed and is kept; an earlier kept one gives way (D-90).
  void _keep(_Row row, Transmission t) {
    final before = row.kept;
    row.kept = t;
    if (before == null) return;
    before.cut = true;
    traceSplitKeptEnd(_report, before, 'a later one ending');
  }

  /// [row]'s kept one while answerable; released [dropAfter] after it began.
  Transmission? _kept(String hop, _Row row) {
    final k = row.kept;
    if (k == null) return null;
    if (DateTime.now().difference(k.started) <= dropAfter) return k;
    _release(hop, row, '${dropAfter.inSeconds} s since it began');
    return null;
  }

  void _release(String hop, _Row row, String why) {
    final k = row.kept;
    if (k == null) return;
    row.kept = null;
    k.cut = true; // an answer still being handed out stops
    traceSplitKeptEnd(_report, k, why);
    if (row.empty) _rows.remove(hop);
  }

  /// Releases every kept one past its 30 s — at an event, never on a clock.
  void _sweep() {
    for (final hop in _rows.keys.toList()) {
      final row = _rows[hop];
      if (row != null) _kept(hop, row);
    }
  }
}
