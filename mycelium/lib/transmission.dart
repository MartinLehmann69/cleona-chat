/// One transmission of two or more parts and how a send ends — what the flow
/// per next hop (`split_flow.dart`, which exports this file) works with. Out
/// of that file for the line budget (S473 TS-1).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

export 'package:mycelium/acknowledgement_mark.dart';

/// How a send ended — what the caller of `Splitter.send` learns.
enum SendEnd {
  /// One part, handed to the shell under a standing link, or released by
  /// the shell when its handshake completed; nothing waits for it.
  sent,

  /// The recipient's end mark arrived: it holds the transmission whole.
  delivered,

  /// Neither end mark nor request within the quiet period after the last part.
  unconfirmed,

  /// Others' transmission beyond the bound per target (§20.2): not taken.
  refused,

  /// The next hop did not answer the shell's handshake, or the node stopped.
  unreachable,

  /// Its sending ended while it waited behind another (§7.1): no part of it
  /// left. Says nothing about the next hop, and nothing is repeated.
  withdrawn,
}

/// The flow key of a next hop — the same form as the shell's.
String hopKey(InternetAddress a, int port) => '${a.address}:$port';

/// One transmission of two or more parts on its way to one next hop.
class Transmission {
  final List<Uint8List> parts; // full packets incl. header, index = seq no.
  final InternetAddress target;
  final int targetPort;

  /// The bytes the caller handed over — what the bound of others counts.
  final int bytes;
  final bool foreign;

  /// Whether the sending it belongs to has ended, acknowledged or given up
  /// (§7.1, §9.3); `null`: it belongs to none that can end.
  final bool Function()? ended;

  /// An own acknowledgement (§9.2): an own message may go before it.
  final bool acknowledges;

  /// With [acknowledges]: `sameAcknowledgement` (`acknowledgement_mark.dart`).
  final String? same;

  /// An own message that was placed before a waiting acknowledgement — set by
  /// the flow (`split_flow.dart`).
  bool ahead = false;
  final Completer<SendEnd> _end = Completer();
  final Completer<void> _whole = Completer();

  /// When its first part went to the shell — set by the flow.
  DateTime started = DateTime(0);

  /// How it ended; `null` while it runs or waits.
  SendEnd? how;

  /// Read only by the TRACE line of its end (`split_trace.dart`, S412 D-1):
  /// when parts last went to the shell, requests answered, parts sent again,
  /// parts the socket did not take.
  DateTime lastOut = DateTime(0);
  int requests = 0, again = 0, notTaken = 0;

  /// Requests answered after it ended for its flow (D-90) — read only by
  /// the TRACE line of its release.
  int late = 0;

  /// The hop gave up, or the drop deadline passed: a send loop still handing
  /// parts to the shell stops. The node's stop does not set it (R-1).
  bool cut = false;

  Transmission(this.parts, this.target, this.targetPort, this.bytes, this.foreign,
      {this.ended, this.acknowledges = false, this.same}) {
    _transmissionOf[_end.future] = this;
  }

  bool get over => ended?.call() ?? false;

  /// The one of [waiting] that says what this own acknowledgement says: for
  /// the same message, by the same way, and with room for all this one
  /// carries beside it (§9.2: prekeys, neighbours) — a longer one goes
  /// itself. Not one whose sending has ended: it will not begin.
  Transmission? alreadyIn(Iterable<Transmission> waiting) => same == null
      ? null
      : waiting.where((w) => w.same == same && w.bytes >= bytes && !w.over).firstOrNull;
  Future<SendEnd> get end => _end.future;
  String get hop => hopKey(target, targetPort);

  /// Ends it for its caller, once — called by the flow only.
  void close(SendEnd end) {
    if (_end.isCompleted) return;
    how = end;
    _end.complete(end);
  }

  /// The recipient's end mark arrived — while it ran, or after it ended
  /// unconfirmed for its flow (D-90): an answer either way (§11.3a).
  void arrivedWhole() {
    if (!_whole.isCompleted) _whole.complete();
  }

  bool isIdentifier(Uint8List id) {
    for (var i = 0; i < 8; i++) {
      if (parts.first[i] != id[i]) return false;
    }
    return true;
  }
}

final Expando<Transmission> _transmissionOf = Expando('transmission');

/// A sending whose answer is the recipient's end mark (§11.3): completes
/// [whole] with it, also when it comes after [sent] ended unconfirmed —
/// a request fails only if it and ALL its repeats stay without an answer
/// (§11.3a). Counts as long as the transmission is kept (D-90). Returns how
/// [sent] ended.
Future<Object?> endMarkAnswers(
    FutureOr<Object?> sent, Completer<void> whole) async {
  void answered() {
    if (!whole.isCompleted) whole.complete();
  }

  if (sent is Future) {
    unawaited(_transmissionOf[sent]?._whole.future.then((_) => answered()));
  }
  final end = await sent;
  if (end == SendEnd.delivered) answered();
  return end;
}
