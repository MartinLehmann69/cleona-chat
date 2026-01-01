/// The collector role of the post box: ask the holders, prove the day key,
/// take over what they hand out, acknowledge it for deletion.
///
/// **A conversation per holder** (v4_2 §8.2 "collection ends", D-44):
/// * **no holder waits for another** — every holder has a row of its own; its
///   first question is open, the next goes out when that one is done.
/// * **a holder is done** when it has handed out the number it announced in
///   its `0x33` (`0x34`: none; `0x37`: refused), or its link has ended
///   unanswered (`unreachable`, §11.6; only the last repeat to a holder
///   silent for more than 2 s renews the link first, [beforeRequest]).
/// * **what is still missing is asked for again** (§11.3) after a quiet
///   period without a new answer — the question, if no task has come, else
///   the unanswered proofs — repeated as §11.3a says ([SilentRounds]). If
///   that brings nothing, the holder is done for this edge; if it answered
///   nothing at all, its address has failed, once per holder and edge
///   ([Silence]); an unreachable holder drops what waits for it (§20.2). No
///   timer runs while answers arrive ([arriving]). "Done" ends the waiting,
///   not the taking over: a later answer is processed as if it were open.
/// * **every piece at once** — `post_box_take.dart` (M-2).
/// * **the request identifier**: every packet back names the question it
///   answers; by its value it is matched only where that names no question
///   held here ([PostBoxCollector._asking]).
/// * **the way** (§8.2 "Collecting"): directly where this device's codes are
///   registered, otherwise through one of those nodes (`post_box_way.dart`);
///   a hop that returns nothing gives way to the next, then directly.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/post_box_holder.dart'
    show Neighbour, Send, kHereItIsHeader, kNodeIdentifierLength;
import 'package:mycelium/post_box_disk.dart' show kIdLength, kValueLength;
import 'package:mycelium/post_box_log.dart'
    show collectOutcome, holdersNamed, talkOpen, valuesNamed;
import 'package:mycelium/post_box_proof.dart';
import 'package:mycelium/channel_collect.dart' show kRelayWait;
import 'package:mycelium/post_box_runs.dart';
import 'package:mycelium/post_box_take.dart';
import 'package:mycelium/post_box_way.dart';
import 'package:mycelium/silence.dart' show Silence, SilentRounds, kRepeatsAtMost;
import 'package:mycelium/split.dart' show kRestPeriod;
import 'package:mycelium/split_flow.dart' show SendEnd;

class PostBoxCollector {
  final Send send;
  final Silence silence; // §11.3a: declares a silent holder's address failed
  final void Function(InternetAddress from, int port, String node)? onNode;
  final void Function(String)? report;
  PostBoxCollector(
      {required this.send, required this.silence, this.onNode, this.report});

  /// Per holder (`adresse:port`): the questions put to it, in turn. The
  /// first is open, the others wait; a holder without a question has no row.
  final Map<String, Queue<Conversation>> _rows = {};

  /// The conversations that ended [TalkEnd.quiet], oldest first — a late
  /// answer finds its question here by the identifier, also when a newer one
  /// has gone to that holder. At most [kLateAtMost]; the oldest drops (§20.2).
  final List<Conversation> _late = [];

  /// The holders declared failed (§11.3a) — ONE per holder and edge, not per question; emptied by [edge], and a holder leaves when it answers.
  final Set<String> _silent = {};
  void edge() => _silent.clear();
  Iterable<Neighbour> get askedHolders => [for (final r in _rows.values) if (r.isNotEmpty) r.first.holder, for (final c in _late) c.holder]; // D73B-2

  /// After [close]: nothing is sent, nothing is taken, no timer runs.
  bool _closed = false;

  /// The node stops: every open and waiting conversation ends without
  /// counting a use and without sending; their runs complete.
  void close() {
    _closed = true;
    final open = [for (final row in _rows.values) ...row];
    _rows.clear();
    _late.clear();
    for (final t in open) {
      t.quiet?.cancel();
      t.end = TalkEnd.dropped;
    }
    open.map((t) => t.of).toSet().forEach(_check);
  }

  /// Called before the LAST repeat of a request or of proofs (§11.8.7) — in the node `Shell.renewIfSilent`.
  void Function(Neighbour holder)? beforeRequest;
  void _beforeLast(Conversation t) { if (t.rounds.silent == kRepeatsAtMost) beforeRequest?.call(t.holder); }

  /// Whether a transmission of [holder] (or a hop) is arriving right now: the
  /// quiet period does not count, a running hand-out is never cut off.
  bool Function(Neighbour holder)? arriving;

  /// Whether a question is open at any holder.
  bool get runs => _rows.isNotEmpty;

  /// Asks [withWhom] for everything under the values of [ask]. At a holder
  /// with an open question this one waits its turn. Every piece goes to
  /// [onPiece] when it arrives; the future completes with all of them once
  /// every asked holder is done.
  Future<List<Uint8List>> collect({
    required List<Question> ask,
    required List<Neighbour> withWhom,
    required BoxWay way,
    bool keep = false,
    PieceTaken? onPiece,
    HolderEnd? onEnd,
  }) {
    if (ways == null && way.kind != BoxWayKind.own) {
      throw StateError('a question for post without a way to a hop (§8.2)');
    }
    final a = CollectionRun(_closed ? const [] : withWhom, ask, way,
        keep: keep, onPiece: onPiece, onEnd: onEnd);
    // Named at the start: a holder that never answers writes no final line.
    report?.call('collect: asks ${holdersNamed(a.holder)} under ${valuesNamed(ask)}');
    for (final t in a.talks.values) {
      final row = _rows.putIfAbsent(neighbourKey(t.holder), Queue.new);
      if (row.length >= kRowAtMost) {
        // R-2: the row of a holder must not grow without bound.
        t.end = TalkEnd.dropped;
        report?.call('collect: the row of ${neighbourKey(t.holder)} is full '
            '($kRowAtMost) — this question is not put to it');
        continue;
      }
      row.add(t);
      if (row.length == 1) _open(t);
    }
    _check(a); // covers withWhom.isEmpty at once
    return a.result.future;
  }

  /// Whether a question of an earlier round still stands at [holder].
  bool busy(Neighbour holder) => _rows.containsKey(neighbourKey(holder));

  /// Of [ask], the questions whose value stands in no question of
  /// [holder]'s row, open or waiting (§8.2 "follow one another": the same
  /// values are not put a second time behind themselves).
  List<Question> unasked(Neighbour holder, List<Question> ask) {
    final row = _rows[neighbourKey(holder)];
    if (row == null) return ask;
    return [
      for (final q in ask)
        if (!row.any((t) => t.of.ask.containsKey(asHex(q.value)))) q
    ];
  }

  /// Which way a question takes (§8.2 "Collecting") — set by the node.
  PostBoxWay? ways;

  /// [t] is the first of its row: its question goes out, directly or through
  /// the next hop not tried for it.
  void _open(Conversation t) {
    final w = ways;
    if (w == null || w.asksDirectly(t.of.way, t.holder)) return _request(t);
    unawaited(w.nextHop(t.of.way, t.holder, t.tried).then((hop) {
      if (_closed || t.end != null) return;
      t.hop = hop;
      _request(t);
    }));
  }

  /// The hop of [t] returned nothing: the question goes out anew the next way.
  /// The holder's task is bound to the hop it went to, so it does not count.
  void _hopFailed(Conversation t) {
    ways?.silentHop(t.hop!);
    t.startAnew();
    _open(t);
  }

  /// [hop] reports no answer from [holder] (§8.2 "Collecting").
  void notReached(Neighbour holder, Neighbour hop) {
    final t = _rows[neighbourKey(holder)]?.firstOrNull, h = t?.hop;
    if (t == null || h == null || ways?.nodeOf(h) != ways?.nodeOf(hop)) return;
    _end(t, TalkEnd.notReached);
  }

  /// The request of [t] to its holder, under a new identifier.
  void _request(Conversation t) {
    _beforeLast(t);
    final packet = collectPacket(
        t.of.ask.values.toList(), SodiumFFI().randomBytes(kCollectLength));
    t.ids.add(asHex(collectRequestId(packet)));
    _send(t, packet, starts: true);
  }

  /// The quiet period of [t] starts anew. It exists only while [t] is open.
  void _listen(Conversation t) {
    t.quiet?.cancel();
    t.quiet = Timer(t.hop == null ? kRestPeriod : kRelayWait, () => _quiet(t));
  }

  /// [kRestPeriod] without a new answer of [t]'s holder (§8.2, as §11.3).
  void _quiet(Conversation t) {
    if (t.end != null) return;
    if (arriving?.call(t.hop ?? t.holder) ?? false) return _listen(t); // parts arriving
    if ((t.progressAtRequest ?? 0) != t.progress) { // else: repeats (§11.3a)
      t.rounds.progress();
    } else if (t.hop != null) {
      return _hopFailed(t); // the hop repeats itself, and says when it fails
    } else if (!t.rounds.again()) {
      return _end(t, TalkEnd.quiet);
    }
    t.progressAtRequest = t.progress;
    final key = neighbourKey(t.holder), random = t.random;
    if (random == null) {
      report?.call('collect: $key silent — the question is asked again');
      return _request(t);
    }
    final open = [
      for (final f in t.of.ask.values)
        if (!t.done(asHex(f.value))) f
    ];
    report?.call('collect: $key silent — the proofs of ${open.length} '
        'value(s) still unanswered go out again');
    _beforeLast(t); // proofs alike (§11.8.7, C-11)
    for (final f in open) {
      t.restart(asHex(f.value));
      _send(t, proofPacket(f, random));
    }
    _listen(t);
  }

  /// A packet of holder [n] carrying [req] — `0x35`, `0x33`, `0x34` or
  /// `0x37`. Returns the open conversation it answers, or `null`; an answer
  /// starts that conversation's quiet period anew.
  Conversation? _from(Neighbour n, Uint8List req) {
    if (_closed) return null;
    final key = neighbourKey(n), id = asHex(req);
    final t = _rows[key]?.firstOrNull;
    if (t != null && t.ids.contains(id)) {
      _silent.remove(key);
      t.answered = true;
      t.progress++;
      _listen(t);
      return t;
    }
    // Ended quiet: what comes all the same is taken over (§8.2), no timer runs.
    final late = _lateAt(key).where((c) => c.ids.contains(id)).firstOrNull;
    if (late != null) _silent.remove(key);
    return late?..answered = true;
  }

  /// The conversations with holder [key] that ended quiet, newest first.
  Iterable<Conversation> _lateAt(String key) =>
      _late.reversed.where((c) => neighbourKey(c.holder) == key);

  /// The conversation with holder [n] an answer under [valueHex] belongs to:
  /// the one its identifier names ([named], §8.2). By the value where that is
  /// none asking it — a refusal under a task the holder does not know (zero),
  /// a question no longer held, a holder that names the newest question (the
  /// state before S403): the open one, else the newest that ended quiet.
  Conversation? _asking(Neighbour n, Conversation? named, String valueHex) {
    final key = neighbourKey(n);
    return [if (named != null) named, ...?_rows[key]?.take(1), ..._lateAt(key)]
        .where((c) => c.random != null && c.of.ask.containsKey(valueHex))
        .firstOrNull;
  }

  /// Sends [p] to the holder of [t]; an `unreachable` end ends [t].
  /// [starts]: the question itself — its quiet period starts when it has
  /// really left (a request held for a handshake leaves when that ends,
  /// §11.6), not when it was handed over.
  void _send(Conversation t, Uint8List p, {bool starts = false}) {
    if (_closed) return;
    if (t.hop case final hop?) {
      unawaited(ways!.hand(hop, t.holder, p).then((left) {
        if (t.end != null || !identical(t.hop, hop)) return;
        if (!left) return _hopFailed(t);
        if (starts) _listen(t);
      }));
      return;
    }
    final s = send(p, t.holder);
    if (s is! Future) {
      if (starts) _listen(t); // a send without flow (probes): out at once
      return;
    }
    unawaited(s.then((end) {
      if (end == SendEnd.unreachable) return _end(t, TalkEnd.unreachable);
      if (starts && t.end == null) _listen(t);
    }, onError: (Object _) {}));
  }

  /// [t] is done; the next question to the same holder goes out — also when
  /// [t] ended quiet: what a holder leaves unanswered delays no other identity
  /// (§8.2). Only when the holder is unreachable what waits drops (§20.2).
  void _end(Conversation t, TalkEnd how) {
    final key = neighbourKey(t.holder);
    if (t.end != null) return; // ended quiet, completed late: it stays held
    t.end = how;
    t.quiet?.cancel();
    final row = _rows[key], done = [t]; // [t] first ([HolderEnd])
    // "Counts as a failed address does" (§8.2): what waits for it drops.
    final failed = how == TalkEnd.unreachable ||
        how == TalkEnd.notReached && !t.answered;
    if (row != null && identical(row.firstOrNull, t)) {
      row.removeFirst();
      if (failed) {
        for (final w in row) {
          w.end = TalkEnd.dropped;
          _check(w.of);
        }
        done.addAll(row);
        row.clear();
      } else if (how == TalkEnd.quiet) {
        _late.add(t); // newest last: the cap drops the oldest (§20.2)
        while (_late.length > kLateAtMost) {
          _late.removeAt(0);
        }
      }
      if (row.isEmpty) {
        _rows.remove(key);
      } else {
        _open(row.first);
      }
    }
    _check(t.of);
    if (how == TalkEnd.unreachable) {
      // The handshake and its repeats failed: the shell has declared it.
      report?.call('collect: $key unreachable — its handshake failed');
    } else if (how == TalkEnd.quiet) {
      // ONE failure per holder and edge, however many questions it leaves.
      final counts = !t.answered && _silent.add(key);
      report?.call('collect: the request for what is missing and its repeats '
          'brought nothing — this question is done for this edge; open: '
          '${talkOpen(t)}${counts ? ' — the holder never answered' : ''}');
      if (counts) silence.failedAddress(t.holder.$1, t.holder.$2, 'collect 0x32');
    }
    for (final c in done) { c.of.onEnd?.call(c); } // the verdict stands (§8.2)
  }

  void _check(CollectionRun a) {
    if (!a.complete || a.result.isCompleted) return;
    a.result.complete(a.found);
    report?.call(collectOutcome(a));
  }

  /// 0x35 `Sorte | Zufall | Knoten | Anfragekennung`: the task of an asked
  /// holder ([answerTask]).
  void onTask(Uint8List packet, Neighbour from) {
    const at = 1 + kRandomLength + kNodeIdentifierLength;
    if (packet.length != at + kRequestIdLength) return;
    final t = _from(from, packet.sublist(at));
    if (t == null || t.random != null) return;
    t.random = packet.sublist(1, 1 + kRandomLength);
    report?.call('collect: ${neighbourKey(from)} answered with its task');
    // What a hop says a holder said names no node: it could be its own word.
    if (t.hop == null) {
      onNode?.call(from.$1, from.$2, asHex(packet.sublist(1 + kRandomLength, at)));
    }
    answerTask(t, _send);
  }

  /// 0x33 `Sorte | Wert | id | Anzahl | Anfragekennung | Inhalt` — [Anzahl]:
  /// the number this holder hands out under this value.
  void onHereItIs(Uint8List packet, Neighbour from) {
    if (packet.length < kHereItIsHeader) return;
    var i = 1;
    final value = packet.sublist(i, i += kValueLength);
    final id = packet.sublist(i, i += kIdLength);
    final count = packet[i++];
    final req = packet.sublist(i, i += kRequestIdLength);
    final content = packet.sublist(i);
    final valueHex = asHex(value);
    // Only under a task that is answered: otherwise there is no random
    // value to which the delete receipt can be bound.
    final t = _asking(from, _from(from, req), valueHex);
    if (t?.random == null) {
      final key = neighbourKey(from); // named only for a holder that was asked
      if (_rows.containsKey(key) || _lateAt(key).isNotEmpty) {
        report?.call('collect: a piece under ${valueHex.substring(0, 8)} from '
            '$key fits no question with a task — it stays with its holder');
      }
      return;
    }
    t!.handed.putIfAbsent(valueHex, () => {}).add(asHex(id)); // a copy counts once
    t.expected[valueHex] = count;
    takeOver(t, value, id, content, from, _send, report);
    if (t.handedOut) _end(t, TalkEnd.answered);
  }

  /// 0x34 `Sorte | Wert | Anfragekennung`: nothing under the value.
  /// 0x37 (same form, [refused]): the proof is refused — no valid proof or
  /// the task unknown; what lies there stays held.
  void onNothingThere(Uint8List packet, Neighbour from, {bool refused = false}) {
    if (packet.length != 1 + kValueLength + kRequestIdLength) return;
    final valueHex = asHex(packet.sublist(1, 1 + kValueLength));
    // Before the proof, or under a value nobody asked: not from the holder.
    final t = _asking(from, _from(from, packet.sublist(1 + kValueLength)), valueHex);
    if (t == null) return;
    t.expected[valueHex] = refused ? t.received(valueHex) : 0;
    if (refused) {
      report?.call('collect: ${neighbourKey(from)} refused '
          '${valueHex.substring(0, 8)}');
    }
    if (t.handedOut) _end(t, TalkEnd.answered);
  }
}
