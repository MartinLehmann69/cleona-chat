/// One request of the durable-object class: handed to the transport's
/// silence rule, answered or failed (v4_2 §11.3a "The transport alone
/// handles silence", owner 13.10.2026). S407 SK-1, S427 RF-3.
///
/// §11.3a: "A packet that expects an answer and gets none within its answer
/// wait is repeated, at most three times. … This holds for every packet that
/// expects an answer, whatever it carries." Every request of `0x90`, `0x92`,
/// `0x95` and `0x97` goes through [DurableAsk] and nowhere else, and
/// [DurableAsk] hands it to [Silence.ask] — the one place where a packet is
/// waited for, repeated and given up, and where its address fails (D-68:
/// only with another neighbour confirmed the same way, `Readiness`). The
/// post box (`post_box_place.dart`, `0x30`) and the keepers
/// (`channel_deposit.dart`, `0x60`) ask the same way. This class repeats,
/// counts and times nothing itself; the callers keep their three calls —
/// [start], [answered], and the failure callback.
///
/// **The answer wait** is [kDurableAnswerWait] after the transmission has
/// ended as §11.3 defines it (§8.2 "placing ends", D-41) — 1.1 s, quiet
/// period 300 ms + answer deadline 800 ms (`endedAfter(kRestPeriod)`), the
/// wait the post box gives its deposit. The splitter's future says how the
/// transmission ended ([SendEnd]); [Silence.ask] reads it:
/// * [SendEnd.sent] / [SendEnd.delivered] — the request left (one part), or
///   the recipient's end mark came: the answer gets its wait, then the
///   request is repeated;
/// * [SendEnd.unconfirmed] — two or more parts without the recipient's end
///   mark (§11.3 "counts as that hop not answering", S426 N6-2): a sending
///   without an answer, repeated at once;
/// * [SendEnd.unreachable] — the shell's handshake stayed unanswered; the
///   shell has declared the address (`Shell.onSilent`), nothing is repeated;
/// * [SendEnd.refused] — the hop took nothing (§20.2): failed without blame.
///
/// **Evidence** (§16.0 "Older 4.2 versions"): a node that has not shown the
/// capability may be a version that discards `0x90`–`0x9F` without an
/// answer; its silence says nothing about its address ([evidence] `false`,
/// as `who_question.dart` does for D-87). The request is still repeated —
/// it is one request, asked once.
///
/// The failure says whether the node was REACHED (S420, BL-2): the LAST
/// sending left as one part or got the end mark, and no answer came. Only a
/// node that took the request and stayed silent lacks the capability
/// (§16.0 "never asked twice"). A node the request never reached says
/// nothing about its capability and is asked again at the next edge (§16.7
/// "deposited again at every edge").
library;

import 'dart:async';
import 'dart:io';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/silence.dart';
import 'package:mycelium/split.dart' show SendEnd;

/// The answer wait after a transmission has ended (§11.3, D-41): quiet
/// period 300 ms + answer deadline 800 ms, as `endedAfter(kRestPeriod)`.
const Duration kDurableAnswerWait = Duration(milliseconds: 1100);

class DurableAsk {
  final Silence _silence;
  final CardAddress _to;
  final Future<SendEnd> Function() _send;

  /// [reached]: the last sending reached the node — one part handed over, or
  /// the recipient's end mark came — and no answer came; false when that
  /// transmission itself failed (unreachable, refused, send error) or ended
  /// without end mark (§11.3: "counts as that hop not answering", S426 N6-2).
  final void Function(String why, bool reached) _failed;

  /// The answer wait of each sending (the probes shorten it).
  final Duration answerWait;

  /// Whether the silence of [_to] counts against its address (§11.3a):
  /// `false` for a node that has not shown the capability (§16.0).
  final bool evidence;

  /// What the request is, for the transport's line (`Silence: …`).
  final String what;

  final Completer<void> _answer = Completer<void>();
  bool _started = false;
  bool _done = false;
  bool _cancelled = false;
  bool _reached = false;
  String _why = 'no answer';

  DurableAsk(this._silence, this._to, this._send, this._failed,
      {this.answerWait = kDurableAnswerWait,
      this.evidence = true,
      this.what = 'durable request'});

  bool get done => _done;

  void start() {
    if (_done || _started) return;
    _started = true;
    unawaited(_silence
        .ask(_answer.future,
            to: InternetAddress.fromRawAddress(_to.address),
            port: _to.port,
            send: (_, __) => _once(),
            wait: answerWait,
            others: false,
            evidence: evidence,
            cancelled: () => _cancelled,
            what: what)
        .then(_ended));
  }

  /// One sending, handed to the transport: remembers how it ended.
  Future<SendEnd> _once() async {
    final SendEnd end;
    try {
      end = await _send();
    } on Object catch (e) {
      _reached = false;
      _why = 'send failed: $e';
      return SendEnd.unreachable;
    }
    _reached = end == SendEnd.sent || end == SendEnd.delivered;
    _why = switch (end) {
      SendEnd.sent ||
      SendEnd.delivered =>
        'no answer after $kSendingsAtMost sendings',
      SendEnd.unconfirmed => 'no answer, no end mark',
      SendEnd.unreachable ||
      SendEnd.refused ||
      SendEnd.withdrawn =>
        'transmission ${end.name}',
    };
    return end;
  }

  /// The transport ended the request: answered (an address), or every
  /// sending stayed without an answer (`null`).
  void _ended(Answered at) {
    if (at != null || _done) return;
    _done = true;
    _failed(_why, _reached);
  }

  /// The answer arrived.
  void answered() {
    _done = true;
    if (!_answer.isCompleted) _answer.complete();
  }

  /// The caller gave up (the node stops, the run ended otherwise): no
  /// further repeat, nothing declared failed (`Silence.ask` [cancelled]).
  void cancel() {
    _done = true;
    if (!_answer.isCompleted) _cancelled = true;
  }
}
