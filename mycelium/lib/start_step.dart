/// The duration of each step of the start, as one log line per step —
/// a MEASUREMENT (S451 W-1/W-2/W-3, `mycelium/berichte/S451-RCA-WIN-START.md`):
/// a start of the Windows daemon stood for minutes without a line, and code
/// and log narrowed the stall down to a section, not to a statement. With
/// these lines ONE start shows which step is the long one.
///
/// It measures and says, nothing else: no wait, no clock, no packet. The
/// step runs exactly as it would without it, and what it throws is thrown
/// on — the line is written all the same, so a step that fails late still
/// shows its time.
library;

/// The prefix of every such line, in the app and in the delivery layer
/// alike — the handle for `grep`.
const String kStartStepPrefix = 'startup step ';

/// Runs [step] and says `startup step <name>: <ms> ms` via [say].
T startStep<T>(String name, void Function(String)? say, T Function() step) {
  final watch = Stopwatch()..start();
  try {
    return step();
  } finally {
    say?.call('$kStartStepPrefix$name: ${watch.elapsedMilliseconds} ms');
  }
}

/// [startStep] for a step that awaits. Its time includes what it waited
/// for, the event loop included.
///
/// It hands back the step's OWN future, not a new one: the caller resumes
/// exactly when it would have without the measurement (no further
/// asynchronous turn in between). The line hangs beside it as a second
/// listener, registered first, so it is written before the caller resumes;
/// an error reaches the caller unchanged through the returned future.
Future<T> startStepAsync<T>(
    String name, void Function(String)? say, Future<T> Function() step) {
  final watch = Stopwatch()..start();
  final Future<T> running;
  try {
    running = step();
  } catch (_) {
    say?.call('$kStartStepPrefix$name: ${watch.elapsedMilliseconds} ms');
    rethrow;
  }
  void line() =>
      say?.call('$kStartStepPrefix$name: ${watch.elapsedMilliseconds} ms');
  running.then((_) => line(), onError: (Object _) => line());
  return running;
}
