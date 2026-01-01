import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/log/log_redaction.dart';

/// Log levels, ordered by increasing severity.
///
/// [trace] sits below [debug] and exists for one purpose: per-destination
/// send-path decisions whose content is constant for a whole round (default-
/// gateway skip, fire-and-forget cut-off, relay cooldown). A node with a few
/// hundred peers emits these hundreds of times in milliseconds. They stay in
/// the log file — where they are genuinely useful for field RCA — but are
/// kept out of the crash-reporter ring, which holds only 500 lines and feeds
/// the 200-line tail of every bug report (§9.5.8). Without the split, a
/// single DHT round fills the whole report window and the actual incident
/// scrolls out. Same rationale as the module-based transport filter in
/// [getReportLines], but resolved per call site instead of per module.
enum LogLevel { trace, debug, info, warn, error }

/// Per-directory sink state for segment rotation (S120 log retention).
class _LogSinkState {
  String date;
  int segment;
  int bytesInSegment;
  DateTime lastCleanup;
  _LogSinkState(this.date, this.segment, this.bytesInSegment, this.lastCleanup);
}

/// Where one flush lands: the segment file and the sink state it belongs to.
typedef _SinkTarget = ({
  File file,
  _LogSinkState state,
  Directory logDir,
  String date,
  DateTime now,
});

class CLogger {
  static final Map<String, CLogger> _instances = {};
  static final Map<String, StringBuffer> _buffers = {};
  static Timer? _flushTimer;

  /// Set by [writeThrough]: every line goes to its file before `_write`
  /// returns, no buffering, no 2 s deadline.
  static bool _writeThrough = false;

  // -- Log retention (S120) --------------------------------------------------
  // Two-dimensional retention: age cap AND total-size budget per logs/ dir.
  // Guarantee: files of today and yesterday are exempt from the BUDGET rule
  // (>=24h coverage), but a runaway day is bounded by the per-day segment cap
  // (oldest segments of that day are dropped first, the newest edge — the
  // most valuable evidence — survives). Segment 0 keeps the legacy name
  // cleona_DATE.log; further segments are cleona_DATE.N.log.
  // Values are channel-specific: beta keeps a week of DEBUG logs for field
  // RCA, live keeps a lean 3 days. Static and overridable for tests.
  static int retentionDays =
      activeNetworkChannel == NetworkChannel.live ? 3 : 7;
  static int totalBudgetBytes = activeNetworkChannel == NetworkChannel.live
      ? 50 * 1024 * 1024
      : 200 * 1024 * 1024;
  static int segmentBytes = activeNetworkChannel == NetworkChannel.live
      ? 16 * 1024 * 1024
      : 64 * 1024 * 1024;
  static int maxSegmentsPerDay =
      activeNetworkChannel == NetworkChannel.live ? 3 : 4;

  static const Duration _cleanupInterval = Duration(hours: 6);
  static final Map<String, _LogSinkState> _sinkStates = {};
  static final RegExp _logFileRe =
      RegExp(r'^cleona_(\d{4}-\d{2}-\d{2})(?:\.(\d+))?\.log$');

  /// Whether console sinks (stdout/stderr) may still be written to.
  ///
  /// A daemon started WITHOUT a console — Windows autostart, the E2E VBS
  /// wrapper (`WScript.Shell.Run(exe, 0, False)`), any service manager — has
  /// no valid stdout/stderr handle. Dart's stdout/stderr are ASYNCHRONOUSLY
  /// buffered, so the write fails later during flush inside
  /// `_StdConsumer.addStream`, i.e. OUTSIDE the try/catch guarding the call.
  /// The resulting unhandled zone error is reported via the zone handler,
  /// which logs at ERROR level — which writes to stderr again, producing the
  /// next failure. That feedback loop, not a single write, is what kills the
  /// daemon (measured 2026-08-05: dead within 151s, no cleona.port; with
  /// redirected handles the same build runs indefinitely).
  ///
  /// Once a console write fails, all console output is switched off process-
  /// wide. File buffers and the ring buffer are unaffected — nothing that is
  /// diagnostically relevant is lost, because without a console the lines had
  /// nowhere to go anyway.
  static bool consoleEnabled = true;

  /// Disable console output permanently after a failed write.
  /// Deliberately silent: reporting this problem through the logger is exactly
  /// the recursion this guard exists to break.
  static void disableConsole(String sink) {
    consoleEnabled = false;
    _ring.add('${DateTime.now().toIso8601String()} [WARN ] [clogger] console '
        'sink "$sink" failed — console output disabled process-wide '
        '(no valid stdout/stderr handle). File logging continues.');
  }

  static bool _sinkWatchRegistered = false;

  /// Watches this process's console sinks and disables console output as soon
  /// as one of them dies.
  ///
  /// A failed stdout/stderr flush NEVER surfaces at the call site: Dart flushes
  /// asynchronously in `_StdConsumer`, so the try/catch around `print`/
  /// `stderr.writeln` in [_log] cannot see it. That is precisely why W-1 killed
  /// the Windows daemon despite those guards — the error escaped to the zone,
  /// the zone handler logged it, and the log wrote to the same dead sink.
  ///
  /// The `done` future is where the error does surface, and it does so in every
  /// process type. Measured 2026-08-05 against a sink whose reader is gone:
  /// bare Dart VM and a compiled Flutter release binary both deliver
  /// `FileSystemException` here — and in the Flutter case
  /// `PlatformDispatcher.onError` is never reached, so the §16.2 invariant
  /// (single global error sink) stays untouched rather than being duplicated
  /// into every entry point (daemon, GUI, foreground service, iOS).
  ///
  /// MUST run before the first console write. Measured: if the flush error
  /// happens first, the future is already completed with an unhandled error and
  /// a `catchError` attached afterwards never fires.
  static void _watchConsoleSinks() {
    if (_sinkWatchRegistered) return;
    _sinkWatchRegistered = true;
    stdout.done.catchError((e) { disableConsole('stdout-done'); return null; });
    stderr.done.catchError((e) { disableConsole('stderr-done'); return null; });
  }

  /// Ring buffer of the most recent log lines (across all modules).
  /// Used by the crash reporter (§9.5) to attach log context to reports.
  static const int _ringCapacity = 500;
  static final List<String> _ring = [];

  /// Separate ring buffer for application-level events (CR, contact state,
  /// KEX, delivery, identity). These are rare but diagnostic-critical and
  /// must not be displaced by high-frequency transport noise.
  static const int _eventCapacity = 200;
  static final List<String> _events = [];

  /// Modules whose DEBUG lines are pure transport noise and should be
  /// excluded from bug reports (but still written to the log file).
  static const _transportModules = {'transport', 'udp-keepalive', 'lan-mcast', 'local-disc'};

  static List<String> getRecentLines([int count = 30]) {
    if (count >= _ring.length) return List.unmodifiable(_ring);
    return List.unmodifiable(_ring.sublist(_ring.length - count));
  }

  /// Returns lines for bug reports: the ring without transport DEBUG noise,
  /// and a line whose text (after its time stamp) equals one of the last
  /// [_reportFold] lines taken is counted there instead of repeated —
  /// `… [x87, last <time>]`. S422: 103 of the 200 report lines were one error
  /// and its reopen within 3 s, and the network change before it was pushed
  /// out (third time this class: 27.07.2026, S406, S422). Only the report
  /// folds; the ring, [getRecentLines] and the log file keep every line.
  static List<String> getReportLines(int maxLines) {
    final out = <({String ts, String rest, int n, String last})>[];
    for (final line in _ring) {
      if (line.contains('[DEBUG]') && _isTransportNoise(line)) continue;
      final cut = line.indexOf(' ');
      final ts = cut < 0 ? '' : line.substring(0, cut);
      final rest = cut < 0 ? line : line.substring(cut);
      final from = out.length - _reportFold < 0 ? 0 : out.length - _reportFold;
      var i = out.length - 1;
      while (i >= from && out[i].rest != rest) {
        i--;
      }
      if (i >= from) {
        final o = out[i];
        out[i] = (ts: o.ts, rest: rest, n: o.n + 1, last: ts);
        continue;
      }
      out.add((ts: ts, rest: rest, n: 1, last: ts));
    }
    final lines = [
      for (final o in out)
        o.n == 1 ? '${o.ts}${o.rest}' : '${o.ts}${o.rest} [x${o.n}, last ${o.last}]',
    ];
    if (lines.length > maxLines) {
      return List.unmodifiable(lines.sublist(lines.length - maxLines));
    }
    return List.unmodifiable(lines);
  }

  /// How far back [getReportLines] looks for an equal line to fold into.
  static const int _reportFold = 4;

  static bool _isTransportNoise(String line) {
    for (final m in _transportModules) {
      if (line.contains('[$m]')) return true;
    }
    return false;
  }

  static List<String> getRecentEvents([int count = 200]) {
    if (count >= _events.length) return List.unmodifiable(_events);
    return List.unmodifiable(_events.sublist(_events.length - count));
  }

  /// B1 (2026-07-27): module names for which the "no log buffer" self-alarm
  /// has already been output (once per module, no flooding).
  static final Set<String> _blindModulesWarned = {};

  /// iOS: mirror log output to this path (Documents/, AFC-accessible).
  /// Set from main.dart via path_provider before any CLogger is created.
  static String? iosMirrorPath;
  static StringBuffer? _iosMirrorBuffer;

  final String module;
  final String? profileDir;

  /// Profile directories being deleted (S405 A-5, §14.7 row 17): no
  /// buffer is kept for them and no flush may recreate `<profile>/logs`.
  /// Until S405 the next 2-s flush brought the deleted directory back,
  /// and a new identity with the same number inherited its logs.
  static final Set<String> _retired = {};

  /// [profileDir] is about to be deleted: pending lines are dropped and
  /// nothing writes there again until [reviveProfile].
  static void retireProfile(String profileDir) {
    _retired.add(profileDir);
    _buffers.remove(profileDir);
    _sinkStates.remove(profileDir);
  }

  /// The appends of [_appendToSink] under way, per profile directory. Each
  /// completes when its file is closed, also after an error.
  static final Map<String, Set<Future<void>>> _appendsUnderWay = {};

  /// [retireProfile], and then waits until no append of this isolate holds a
  /// file of [profileDir] open any more. For a host that is about to delete
  /// the directory: Windows refuses to delete an open file, and the deletion
  /// is synchronous — an append between its open and its close could not end
  /// before it (S469 00W12-B). No new append can start meanwhile, the
  /// profile is retired first.
  static Future<void> retireProfileSettled(String profileDir) async {
    retireProfile(profileDir);
    await Future.wait([...?_appendsUnderWay[profileDir]]);
  }

  /// [profileDir] is (re)created — identity numbers are reused.
  static void reviveProfile(String profileDir) => _retired.remove(profileDir);

  /// S430-NT00W12-2 measurement: files this process holds open for an
  /// append right now (between open and close in [_lockedAppend] and
  /// [_lockedAppendSync]). Output only — read by a failed identity
  /// deletion to say whether the own logger held a file under it.
  static final Set<String> _appendingNow = {};

  /// The files under [dir] this process is appending to right now, relative
  /// to [dir]; empty when none.
  static List<String> appendingUnder(String dir) => [
        for (final p in _appendingNow)
          if (p.startsWith(dir)) p.substring(dir.length)
      ];

  /// S470 L5-12 measurement, read only: whether the not yet written buffer
  /// of [profileDir] holds [text], and how many appends of [_appendToSink]
  /// are under way for it (a timer flush that already took the buffer).
  /// Changes nothing — `StringBuffer.toString` leaves the buffer as it is.
  static ({bool buffered, int appendsUnderWay}) pendingFor(
          String profileDir, String text) =>
      (
        buffered: _buffers[profileDir]?.toString().contains(text) ?? false,
        appendsUnderWay: _appendsUnderWay[profileDir]?.length ?? 0,
      );

  CLogger(this.module, {this.profileDir}) {
    if (profileDir != null &&
        !_retired.contains(profileDir) &&
        !_buffers.containsKey(profileDir)) {
      _buffers[profileDir!] = StringBuffer();
    }
    // HERE STOOD `_ensureFlushTimer()`, and that was a process anchor.
    //
    // A `Timer.periodic` keeps the Dart VM alive as long as it is not
    // cancelled. It was armed on EVERY logger construction
    // — even for a logger that never wrote a line — and
    // nobody except the static [dispose] ever took it back.
    // Result: every standalone program that builds a `CLogger` anywhere
    // no longer terminates. Measured on 01.09.2026: a program
    // that ONLY constructs a `CLogger` ran after its last
    // output (9 ms) into the 30 s cap; `smoke_call_plane_d` reported
    // 24/24 green and then hung for over 120 s.
    //
    // Why it went unnoticed so long: 183 of the 249 smoke files end
    // unconditionally with `exit(...)`, and `exit` does not ask timers. The crutch
    // hid the defect, it did not fix it.
    //
    // The deadline is now armed on WRITING (see [_log]).
    // The promise from C-3 thus holds unchanged — every buffered line
    // has a flush pending within 2 s —, and a process that has nothing
    // more to write ends.
  }

  factory CLogger.get(String module, {String? profileDir}) {
    final key = '$module:$profileDir';
    return _instances.putIfAbsent(key, () => CLogger(module, profileDir: profileDir));
  }

  /// File-only logging for high-frequency, low-information send-path lines.
  /// See [LogLevel.trace] for why these must not reach the report ring.
  void trace(String msg) => _log(LogLevel.trace, msg);
  void debug(String msg) => _log(LogLevel.debug, msg);
  void info(String msg) => _log(LogLevel.info, msg);
  void warn(String msg) => _log(LogLevel.warn, msg);
  void error(String msg) => _log(LogLevel.error, msg);

  /// Log a diagnostic event that survives transport noise in bug reports.
  /// Use for: CR sent/received/accepted, contact state changes, KEX
  /// decisions, delivery receipts, identity events, QR scans.
  void event(String msg) {
    // Redaction ONCE, then fill both sinks with the same result.
    // The event ring builds its line itself and would otherwise write past
    // the redactor — and exactly this ring goes via
    // `getRecentEvents()` into the crash report (§9.5.8).
    final safeMsg = LogRedaction.apply(msg);
    final safeModule = LogRedaction.apply(module);
    final ts = DateTime.now().toIso8601String();
    _events.add('$ts [EVENT] [$safeModule] $safeMsg');
    if (_events.length > _eventCapacity) _events.removeAt(0);
    _write(LogLevel.info, safeMsg, safeModule);
  }

  /// Redaction at the SINK POINT. See [LogRedaction] for the justification
  /// why it stands here and not at the 1694 call sites.
  void _log(LogLevel level, String msg) =>
      _write(level, LogRedaction.apply(msg), LogRedaction.apply(module));

  void _write(LogLevel level, String msg, String module) {
    final now = DateTime.now();
    final ts = now.toIso8601String();
    final levelStr = level.name.toUpperCase().padRight(5);
    final line = '$ts [$levelStr] [$module] $msg';

    // TRACE and DEBUG only go to the file buffer — console output is INFO+.
    // On Android this avoids main-thread I/O flooding; on Windows it
    // prevents the console window from scrolling endlessly with packet-
    // level noise that makes the machine look like "all hell is breaking loose".
    // Register the sink watch BEFORE the first console write — see
    // [_watchConsoleSinks]: attaching it after the first failed flush is too
    // late, the future has already completed with an unhandled error.
    if (!_sinkWatchRegistered) _watchConsoleSinks();

    // Write-through (the process's last moments, [writeThrough]): the file
    // comes FIRST. A SIGKILL can land between the console copy and the file
    // append; with the console first, a line a watcher saw printed was not
    // on disk (S407-INTEGRATION B-16, smoke_daemon_sigterm_log A2/A3).
    final buffer = profileDir != null ? _buffers[profileDir] : null;
    final fileFirst = _writeThrough && buffer != null;
    if (fileFirst) {
      buffer.writeln(line);
      _flushAllSync();
    }

    if (consoleEnabled && level != LogLevel.debug && level != LogLevel.trace) {
      try {
        // The ONLY `print` in `lib/` (S366) — and it must stay so:
        // this IS the console sink of CLogger, a `_log` call here
        // would be an infinite loop. Every other `print` in `lib/` would go
        // past `smoke_log_kein_nutzerinhalt_guard`, which only reads
        // `_log.(info|warn|error|event)`. Not this place: it
        // writes only AFTER the filtering, and only INFO+ — exactly the
        // band the guard checks.
        // ignore: avoid_print
        print(line);
      } catch (_) {
        disableConsole('print');
      }
    }

    // ERROR-level: also write to stderr directly (synchronous, no buffer).
    // Survives logger/buffer failure modes; lands in the wrapper's stderr-capture
    // so a stack trace is visible even when the process dies before the 2s
    // periodic flush runs. See C-3 (B-4 daemon crash without trace).
    if (consoleEnabled && level == LogLevel.error) {
      try { stderr.writeln(line); } catch (_) {
        disableConsole('stderr');
      }
    }

    // Ring buffer for crash reporter. TRACE is deliberately excluded: the
    // ring holds 500 lines and feeds the 200-line report tail (§9.5.8), so
    // a few hundred per-destination send-path lines would evict everything
    // diagnostically useful within milliseconds. Field evidence (bug report
    // 2026-07-27): 155 of 199 report lines were two such messages and the
    // report covered only 3.5 s. The lines remain in the file buffer below.
    if (level != LogLevel.trace) {
      _ring.add(line);
      if (_ring.length > _ringCapacity) _ring.removeAt(0);
    }

    // Buffer for file write (already written above in write-through)
    if (buffer != null) {
      if (!fileFirst) buffer.writeln(line);
    } else if (consoleEnabled &&
        !_retired.contains(profileDir) &&
        _blindModulesWarned.add(module)) {
      // B1 (2026-07-27) self-alarm: a module without profileDir logs into
      // nothing — the line only goes into console + ring buffer, NEVER into
      // logs/cleona_*.log. Exactly thus all [resolver] lines
      // (D1 trust anchor) disappeared from both log files. Once per module name, so that
      // the alarm itself does not become flooding; stderr, because it must also be
      // visible when the file pipeline does not work.
      try {
        stderr.writeln('$ts [WARN ] [clogger] Module "$module" has no '
            'log buffer (profileDir=${LogRedaction.apply(profileDir ?? 'null')}) '
            '— its lines end up in '
            'NO log file, only in console + ring buffer. '
            'Pass through CLogger.get("$module", profileDir: ...).');
      } catch (_) {}
    }

    // iOS mirror: duplicate ALL log lines to the AFC-accessible Documents path
    if (iosMirrorPath != null) {
      (_iosMirrorBuffer ??= StringBuffer()).writeln(line);
    }

    // THE DEADLINE IS ARMED HERE, NOT IN THE CONSTRUCTOR. Only a
    // line that REALLY lies in a buffer needs a flush.
    // BOTH buffers, not only the file buffer: with `profileDir == null`
    // there is no file buffer, but the iOS mirror fills up
    // nonetheless — arming only on `buffer` would leave it unflushed.
    if (_writeThrough) {
      _flushAllSync();
    } else if (_buffers.isNotEmpty || _iosMirrorBuffer != null) {
      _ensureFlushTimer();
    }
  }

  /// From now on every line is on disk before the call that logged it
  /// returns; what is still buffered is written first.
  ///
  /// For the process's last moments (S407-KLEIN3). A daemon that receives
  /// SIGTERM is often ended before its shutdown completes — on a session
  /// logout the X server goes away at the same moment and the process does
  /// not live to the [flushAll] at the end of `shutdownAll`. Measured on
  /// a test node 09.10.2026 12:01:45: `SIGTERM received` … `Plane D: deregistered`
  /// existed only in the console copy; the day log ends at 12:01:42. Since
  /// S395-2 the console copy is no longer kept on Linux (it repeated the
  /// whole log), so the buffered lines would be gone everywhere.
  ///
  /// This is the established remedy for a buffered logger at shutdown
  /// (immediate flush, as logback's `immediateFlush` / a syslog writer):
  /// one locked append per line, which costs nothing for the few dozen lines
  /// of a shutdown and is not meant for normal operation. One-way: there is
  /// no way back, the process is ending. Idempotent.
  ///
  /// A timer flush already under way when this is called has taken its
  /// content out of the buffer and finishes asynchronously. The lines from
  /// here on go to the next segment meanwhile ([_appendToSinkSync]).
  static void writeThrough() {
    if (_writeThrough) return;
    _writeThrough = true;
    _flushTimer?.cancel();
    _flushTimer = null;
    _flushAllSync();
  }

  /// Synchronous counterpart of [flushAll], used by [writeThrough].
  static void _flushAllSync() {
    for (final entry in Map.of(_buffers).entries) {
      final buffer = entry.value;
      if (buffer.isEmpty) continue;
      final content = buffer.toString();
      buffer.clear();
      try {
        _appendToSinkSync(entry.key, content);
      } catch (_) {
        // Non-fatal: logging should never crash the app
      }
    }
    if (iosMirrorPath != null && _iosMirrorBuffer != null && _iosMirrorBuffer!.isNotEmpty) {
      final content = _iosMirrorBuffer!.toString();
      _iosMirrorBuffer!.clear();
      try {
        _appendToSinkSync(iosMirrorPath!, content);
      } catch (_) {}
    }
  }

  /// The flush deadline. **One-shot timer, not a permanent runner** — see the
  /// justification at the constructor.
  ///
  /// It resets itself before it flushes: the next
  /// written line then arms again. Between two lines there is thus
  /// at most one pending timer, and after the last line
  /// exactly one — it expires, flushes, and the process is free.
  static void _ensureFlushTimer() {
    _flushTimer ??= Timer(const Duration(seconds: 2), () {
      _flushTimer = null;
      flushAll();
    });
  }

  static Future<void> flushAll() async {
    for (final entry in Map.of(_buffers).entries) {
      final dir = entry.key;
      final buffer = entry.value;
      if (buffer.isEmpty) continue;

      final content = buffer.toString();
      buffer.clear();

      try {
        await _appendToSink(dir, content);
      } catch (_) {
        // Non-fatal: logging should never crash the app
      }
    }

    // iOS mirror flush — writes to Documents/logs/ (AFC-accessible)
    if (iosMirrorPath != null && _iosMirrorBuffer != null && _iosMirrorBuffer!.isNotEmpty) {
      final content = _iosMirrorBuffer!.toString();
      _iosMirrorBuffer!.clear();
      try {
        await _appendToSink(iosMirrorPath!, content);
      } catch (_) {}
    }

    // A flush that began earlier took its lines out of the buffer already;
    // whoever awaits this one ends the process next (S471 L5-12).
    await Future.wait([for (final open in _appendsUnderWay.values) ...open]);
  }

  /// Append to the current segment of `$baseDir/logs`, rotating segments and
  /// running retention cleanup (at startup, day roll and every 6h).
  static Future<void> _appendToSink(String baseDir, String content) async {
    final target = _sinkTarget(baseDir);
    if (target == null) return;
    final append = _lockedAppend(target.file, content);
    // Never fails: who waits for the file to be closed does not care how
    // the append ended.
    final closed = append.then<void>((_) {}, onError: (Object _) {});
    (_appendsUnderWay[baseDir] ??= {}).add(closed);
    try {
      await append;
    } finally {
      final open = _appendsUnderWay[baseDir];
      open?.remove(closed);
      if (open != null && open.isEmpty) _appendsUnderWay.remove(baseDir);
    }
    _afterAppend(target, content.length);
  }

  /// [_appendToSink] with synchronous I/O, for [writeThrough]. While an
  /// append is under way for the segment, synchronous code cannot wait for
  /// it and must not write into it, and [content] must not wait either — a
  /// SIGKILL may be next (`smoke_daemon_sigterm_log` A2). It opens the next
  /// segment instead: on disk at once, and behind the open append in order.
  static void _appendToSinkSync(String baseDir, String content) {
    var target = _sinkTarget(baseDir);
    if (target == null) return;
    while (_appendTail.containsKey(target!.file.path)) {
      _nextSegment(target);
      target = _sinkTarget(baseDir);
      if (target == null) return;
    }
    _lockedAppendSync(target.file, content);
    _afterAppend(target, content.length);
  }

  /// The segment file a flush for [baseDir] appends to, with the sink state
  /// it belongs to; null for a retired profile.
  static _SinkTarget? _sinkTarget(String baseDir) {
    // A flush already under way must not bring a deleted profile back.
    if (_retired.contains(baseDir)) return null;
    final logDir = Directory('$baseDir/logs');
    if (!logDir.existsSync()) {
      logDir.createSync(recursive: true);
    }
    final now = DateTime.now();
    final date = now.toIso8601String().substring(0, 10);

    var state = _sinkStates[baseDir];
    if (state == null || state.date != date) {
      state = _initSinkState(logDir, date, now);
      _sinkStates[baseDir] = state;
      _cleanup(logDir, now);
    }
    return (
      file: File(_segmentPath(logDir, date, state.segment)),
      state: state,
      logDir: logDir,
      date: date,
      now: now,
    );
  }

  static void _nextSegment(_SinkTarget t) {
    t.state.segment++;
    t.state.bytesInSegment = 0;
    _enforceDayCap(t.logDir, t.date, t.state.segment);
  }

  /// Segment rotation and retention after [length] characters were appended.
  static void _afterAppend(_SinkTarget t, int length) {
    final state = t.state;
    final logDir = t.logDir;
    final now = t.now;
    state.bytesInSegment += length;

    if (state.bytesInSegment >= segmentBytes) _nextSegment(t);

    if (now.difference(state.lastCleanup) > _cleanupInterval) {
      state.lastCleanup = now;
      _cleanup(logDir, now);
    }
  }

  /// Appends [content] under an EXCLUSIVE file lock.
  ///
  /// ── WHY `FileMode.append` IS NOT ENOUGH ─────────────────────────
  ///
  /// Here stood `file.writeAsString(content, mode: FileMode.append)`.
  /// That loses log lines as soon as two processes write to the same file
  /// — and since the GUI brings up the keyring itself,
  /// two-process operation is the normal case: `main.dart` builds four times
  /// `CLogger.get('v41', profileDir: service.profileDir)`, i.e. onto
  /// THE SAME directory the service writes into.
  ///
  /// MEASURED ON 06.09.2026, on LINUX, three processes of 500 lines of
  /// 201 B each into one file:
  ///
  ///     arrived      1149 of 1500 lines  (351 lost, 23 %)
  ///     torn            2 lines (one starts with 81x'A' and
  ///                     ends in 'B' — in the middle of the word)
  ///     bytes      231 170 of 301 500
  ///
  /// The finding read "Windows CRT quirk, on POSIX O_APPEND is atomic
  /// per write, so as expected not there". The
  /// measurement refutes that, and `strace` says why — Dart does not
  /// request O_APPEND at all:
  ///
  ///     openat(..., O_RDWR|O_CREAT|O_CLOEXEC, 0666) = 9
  ///     lseek(9, 0, SEEK_END)                       = 402
  ///     write(9, "AAAA...", 201)                    = 201
  ///
  /// "Jump to the end, then write" is atomic between processes on
  /// NO platform. The defect is thus not
  /// Windows-specific, but everywhere.
  ///
  /// ── WHY A LOCK AND NOT ONE FILE PER PROCESS ─────────────────
  ///
  /// Both ways heal the tear. One file per process
  /// (`cleona_DATE.<pid>.log`) however costs the retention rule: the
  /// daily cap [maxSegmentsPerDay] deletes "the oldest segments
  /// of this day" and needs for that an order that a
  /// process number does not have — it would either no longer apply
  /// or delete the file of a RUNNING process. In addition
  /// [_initSinkState] would lose its meaning, and diagnostics would have to merge N files
  /// by timestamp to read the one sequence that
  /// matters in the field (GUI and service alternating).
  ///
  /// What the crash report collects is changed by NEITHER of the two ways:
  /// re-measured on 06.09.2026, `crash_reporter.dart` (:102,
  /// :221, :279) and `contact_issue_reporter.dart` (:31) read exclusively
  /// the ring in memory, never a file.
  ///
  /// The lock costs one operation per flush, i.e. at most one
  /// every 2 s per process (see [_ensureFlushTimer]).
  ///
  /// The lock keeps OTHER processes out. On POSIX it belongs to the process
  /// (`fcntl`), so a second append of this one would pass it, read the same
  /// end and overwrite the first (S471 L5-12: 61 of 105 lines gone where a
  /// timer flush met an explicit one). Within the process the appends to a
  /// file therefore run one after another, in the order they were asked for.
  static Future<void> _lockedAppend(File file, String content) async {
    final bytes = utf8.encode(content);
    final before = _appendTail[file.path];
    final done = Completer<void>();
    _appendTail[file.path] = done.future;
    if (before != null) await before;
    _appendingNow.add(file.path);
    try {
      final raf = await file.open(mode: FileMode.writeOnlyAppend);
      try {
        // `blockingExclusive` waits instead of failing. Under the lock
        // the end position is determined ANEW — it is the value that
        // another process may have just changed.
        await raf.lock(FileLock.blockingExclusive);
        try {
          await raf.setPosition(await raf.length());
          await raf.writeFrom(bytes);
          await raf.flush();
        } finally {
          await raf.unlock();
        }
      } finally {
        await raf.close();
      }
    } finally {
      _appendingNow.remove(file.path);
      if (identical(_appendTail[file.path], done.future)) {
        _appendTail.remove(file.path);
      }
      done.complete();
    }
  }

  /// The last append asked for per file, while one is under way or waiting
  /// for its turn; completes when its file is closed, never with an error.
  static final Map<String, Future<void>> _appendTail = {};

  /// [_lockedAppend] with synchronous I/O — same lock, same re-read end.
  /// Only while no append of this process is under way for [file]
  /// ([_appendToSinkSync]).
  static void _lockedAppendSync(File file, String content) {
    final bytes = utf8.encode(content);
    _appendingNow.add(file.path);
    try {
      final raf = file.openSync(mode: FileMode.writeOnlyAppend);
      try {
        raf.lockSync(FileLock.blockingExclusive);
        try {
          raf.setPositionSync(raf.lengthSync());
          raf.writeFromSync(bytes);
          raf.flushSync();
        } finally {
          raf.unlockSync();
        }
      } finally {
        raf.closeSync();
      }
    } finally {
      _appendingNow.remove(file.path);
    }
  }

  static String _segmentPath(Directory logDir, String date, int segment) =>
      segment == 0
          ? '${logDir.path}/cleona_$date.log'
          : '${logDir.path}/cleona_$date.$segment.log';

  /// Resume at the highest existing segment of [date] (restart-safe: appends
  /// continue where the previous process stopped instead of resetting to 0).
  static _LogSinkState _initSinkState(
      Directory logDir, String date, DateTime now) {
    var segment = 0;
    var bytes = 0;
    try {
      for (final f in logDir.listSync().whereType<File>()) {
        final m = _logFileRe.firstMatch(f.uri.pathSegments.last);
        if (m == null || m.group(1) != date) continue;
        final seg = int.parse(m.group(2) ?? '0');
        if (seg >= segment) {
          segment = seg;
          bytes = f.lengthSync();
        }
      }
    } catch (_) {}
    return _LogSinkState(date, segment, bytes, now);
  }

  /// Per-day cap: after opening segment [newSegment], drop the oldest
  /// segments of the same day beyond [maxSegmentsPerDay].
  static void _enforceDayCap(Directory logDir, String date, int newSegment) {
    try {
      for (var seg = 0; seg <= newSegment - maxSegmentsPerDay; seg++) {
        final f = File(_segmentPath(logDir, date, seg));
        if (f.existsSync()) f.deleteSync();
      }
    } catch (_) {}
  }

  /// Age + budget cleanup. Oldest files go first; files of today and
  /// yesterday are exempt from the budget rule (>=24h guarantee).
  static void _cleanup(Directory logDir, DateTime now) {
    try {
      final today = now.toIso8601String().substring(0, 10);
      final yesterday = now
          .subtract(const Duration(days: 1))
          .toIso8601String()
          .substring(0, 10);
      final cutoff = now
          .subtract(Duration(days: retentionDays - 1))
          .toIso8601String()
          .substring(0, 10);

      final entries = <({String date, int seg, File file, int size})>[];
      for (final f in logDir.listSync().whereType<File>()) {
        final m = _logFileRe.firstMatch(f.uri.pathSegments.last);
        if (m == null) continue;
        entries.add((
          date: m.group(1)!,
          seg: int.parse(m.group(2) ?? '0'),
          file: f,
          size: f.lengthSync(),
        ));
      }

      // ISO dates compare lexicographically.
      var total = 0;
      final kept = <({String date, int seg, File file, int size})>[];
      for (final e in entries) {
        if (e.date.compareTo(cutoff) < 0) {
          e.file.deleteSync();
        } else {
          kept.add(e);
          total += e.size;
        }
      }
      if (total <= totalBudgetBytes) return;

      kept.sort((a, b) {
        final d = a.date.compareTo(b.date);
        return d != 0 ? d : a.seg.compareTo(b.seg);
      });
      for (final e in kept) {
        if (total <= totalBudgetBytes) break;
        if (e.date == today || e.date == yesterday) continue;
        e.file.deleteSync();
        total -= e.size;
      }
    } catch (_) {
      // Non-fatal: retention must never take down logging.
    }
  }

  static void dispose() {
    _flushTimer?.cancel();
    _flushTimer = null;
    flushAll();
  }
}
