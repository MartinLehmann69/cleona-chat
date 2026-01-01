/// One run of a body at a time; a call while it runs is folded into exactly
/// one more run after it (V4.2 §11.9 "Only a genuine address change … produces
/// a single write to 2–3 relays").
///
/// WHY (S459 OC-1, `berichte/S459-RCA-OUTSIDE-CLOCK.md`): `OutsideSource.write`
/// is called from several edges (round end, address learned, mapping granted,
/// family evidenced open) and from the clock of §5.4. It remembers what it
/// wrote only once the relays acknowledged. Two calls inside one write
/// therefore both passed the refresh gate and both wrote — measured on a slow
/// test lane: nine entries at the relay for one address change, four of them
/// still with the old address after the change.
///
/// The later call must not be dropped: it may carry a change made while the
/// first one ran (built before it). So it runs once more, after the running
/// one — the pattern of `BundleBox.depositSoon` (`mailbox_recovery_bundle.dart`). Any further calls in
/// the meantime share that one run. No timer, no packet of its own.
library;

class OneAtATime {
  OneAtATime(this._body);

  final Future<void> Function() _body;
  Future<void>? _running;
  Future<void>? _again;

  /// Runs the body now, or — while it runs — once more after it. The future
  /// completes when the run that covers this call has ended.
  Future<void> run() {
    final running = _running;
    if (running == null) return _start();
    return _again ??= running.then((_) {
      _again = null;
      return _start();
    });
  }

  Future<void> _start() {
    final f = _body();
    _running = f;
    return f.whenComplete(() {
      if (identical(_running, f)) _running = null;
    });
  }
}
