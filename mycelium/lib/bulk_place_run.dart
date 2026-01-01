/// Placing on lane 3 to all holders of a transfer at once, each at its own
/// rate (S457 F-6 stage 1). `bulk_place.dart` negotiates the holders; this
/// file sends them their pieces.
///
/// Per holder a [RateControl], started at [kRateStart] divided by the
/// number of holders, at least `R_bulk`. A window is a run of rate × 2 s
/// pieces to that holder, then the quiet of [kHeldQuiet] after which the
/// holder states in its `0x53` what it holds under the tag — every 4.2
/// holder does so after every quiet. The rise of that count against the
/// pieces of the run is the window's loss; no `0x53` within
/// [kRunAnswerWait] counts as loss. All holders together stay at or below
/// [kRMax]. A count at the ceiling of the field (65,535) judges nothing:
/// the rate holds. No packet is new; an older holder sees only another
/// spacing.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:mycelium/bulk_piece.dart';
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/rate_control.dart';

/// How long the sender waits for a holder's `0x53` after a run: the
/// holder's quiet ([kHeldQuiet], 300 ms) plus the way back (S457 F-6).
const Duration kRunAnswerWait = Duration(milliseconds: 1100);

/// The run of one window lasts this many seconds at the current rate.
const int kRunSeconds = 2;

/// One accepted holder of a placing: its pieces (all its shares, share by
/// share), its final count and its rate.
class PlaceHolder {
  final CardAddress to;
  final List<int> pieces = [];

  /// The count of the last `0x53` heard under the tag.
  int latest = 0;

  /// Completed once the holder stated all its pieces.
  final done = Completer<void>();
  late final RateControl rate;
  Completer<int>? _answer;

  PlaceHolder(this.to);

  int get assigned => pieces.length;

  /// A `0x53` of this holder under the tag: what it holds now.
  void held(int count) {
    latest = count;
    if (count >= assigned && !done.isCompleted) done.complete();
    final a = _answer;
    _answer = null;
    if (a != null && !a.isCompleted) a.complete(count);
  }

  /// The next `0x53`, or `null` after [kRunAnswerWait].
  Future<int?> _next() async {
    final a = _answer = Completer<int>();
    try {
      return await a.future.timeout(kRunAnswerWait);
    } on TimeoutException {
      if (identical(_answer, a)) _answer = null;
      return null;
    }
  }
}

/// Sends every holder of [holders] its pieces, all at once. [packet] builds
/// the `0x52` piece of piece number i; [sent] is called once per piece.
Future<void> placeAll(
    List<PlaceHolder> holders,
    Uint8List Function(int i) packet,
    void Function(Uint8List packet, CardAddress to) send,
    void Function(CardAddress to) sent,
    {void Function(String)? report,
    String name = ''}) async {
  if (holders.isEmpty) return;
  final start = max(kRBulk, kRateStart ~/ holders.length);
  for (final h in holders) {
    h.rate = RateControl(start,
        onChange: (was, now, why) => report?.call(
            'Bulk: placing $name: rate to ${h.to} $was -> $now/s ($why)'));
  }
  int others(PlaceHolder h) => holders.fold(
      0, (n, x) => identical(x, h) ? n : n + x.rate.rate);
  await Future.wait([
    for (final h in holders) _one(h, packet, send, sent, () => kRMax - others(h))
  ]);
}

Future<void> _one(
    PlaceHolder h,
    Uint8List Function(int i) packet,
    void Function(Uint8List packet, CardAddress to) send,
    void Function(CardAddress to) sent,
    int Function() room) async {
  final pace = BulkPace(h.rate.rate);
  var base = h.latest;
  var open = 0; // pieces sent since the last count heard
  var at = 0;
  while (at < h.pieces.length) {
    pace.rate = h.rate.rate;
    final run = min(h.pieces.length - at, max(1, h.rate.rate * kRunSeconds));
    for (var k = 0; k < run; k++) {
      await pace.turn();
      send(packet(h.pieces[at++]), h.to);
      sent(h.to);
    }
    open += run;
    final c = await h._next();
    if (c == null) {
      h.rate.halve('no 0x53 within ${kRunAnswerWait.inMilliseconds} ms');
      continue; // the next count judges both runs
    }
    // Below the last count (a late answer to the open) or at the ceiling
    // of the field: a new base, no judgement.
    if (c >= base && c < 0xFFFF) {
      h.rate.window(open, c - base, room: room(), what: 'held: ');
    }
    base = c;
    open = 0;
  }
}
