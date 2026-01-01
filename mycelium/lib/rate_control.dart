/// The rate of one transfer on lanes 2 and 3 (S457 F-6 stage 1, owner
/// E-11: "a measurement is only a snapshot of the current surroundings").
///
/// One controller per transfer — lane 2 one, a placing on lane 3 one per
/// holder. It judges windows: pieces sent against pieces that arrived.
/// - Start-up: after every window without loss (below 2 % missing) the
///   rate doubles, until the first window with loss.
/// - From then on the loss rule of the calls (`edc7f892e`, §17.5): below
///   2 % +5 %, between 2 and 10 % it holds, above 10 % it halves.
/// - Never below [kRBulk], never above [kRMax].
/// Every transfer starts anew: nothing is kept, nothing is sent to learn a
/// rate, no clock runs — a window ends with a signal the lane already has.
library;

import 'dart:math';

import 'package:mycelium/bulk_piece.dart' show kRBulk;

/// The upper bound of one transfer — on lane 3 all holders of a placing
/// together. A setting, not a measurement (S457 F-6, O-1).
const int kRMax = 2048;

/// Where a transfer starts: lane 2 at this rate, a placing each holder at
/// this rate divided by the number of holders, at least [kRBulk].
const int kRateStart = 256;

/// Below this share missing a window counts as without loss.
const double kLossNone = 0.02;

/// Above this share missing the rate halves.
const double kLossHalve = 0.10;

/// Growth per window without loss after the start-up.
const double kRateGrowth = 1.05;

class RateControl {
  final int floor;
  final int ceiling;

  /// Called on every change — the caller writes the log line.
  final void Function(int was, int now, String why)? onChange;
  int _rate;
  bool _startUp = true;

  RateControl(int start,
      {this.floor = kRBulk, this.ceiling = kRMax, this.onChange})
      : _rate = start.clamp(floor, ceiling);

  /// Pieces (frames) per second.
  int get rate => _rate;

  /// Still doubling: no window with loss seen yet.
  bool get startUp => _startUp;

  /// The share of [sent] that did not arrive; [got] above [sent] (pieces in
  /// flight from the window before) counts as no loss.
  static double lossOf(int sent, int got) =>
      sent <= 0 ? 0 : max(0, sent - got) / sent;

  /// One window: [sent] pieces, of which [got] arrived. [room]: at most
  /// this rate may be reached (lane 3: [kRMax] minus the other holders);
  /// it never lowers the rate. [what] opens the reason in the log line.
  void window(int sent, int got, {int? room, String what = ''}) {
    if (sent <= 0) return;
    final loss = lossOf(sent, got);
    final why = '$what$got of $sent, ${(loss * 100).toStringAsFixed(1)} % missing';
    if (loss > kLossHalve) return halve(why);
    if (loss >= kLossNone) {
      _startUp = false; // the first loss ends the start-up; the rate holds
      return;
    }
    final up = _startUp ? _rate * 2 : max(_rate + 1, (_rate * kRateGrowth).round());
    _set(max(_rate, min(up, min(ceiling, room ?? ceiling))), why);
  }

  /// Halves the rate, not below [floor] — a window above 10 % missing, a
  /// request naming more than 10 %, or a holder that did not answer.
  void halve(String why) {
    _startUp = false;
    _set(max(floor, _rate ~/ 2), why);
  }

  /// Back to [floor] — a holder's hand-out that got no mark for
  /// `kMarkFallBack` pieces (`bulk_hand_out.dart`, S457 F-6 stage 2).
  void fallBack(String why) {
    _startUp = false;
    _set(floor, why);
  }

  void _set(int now, String why) {
    final was = _rate;
    if (now == was) return;
    _rate = now;
    onChange?.call(was, now, why);
  }
}
