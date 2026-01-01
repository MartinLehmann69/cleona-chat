import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'package:cleona/core/platform/app_paths.dart';

// The binding to `libcleona_mactray.dylib` (macos/cleona_mactray/): the
// macOS menu bar icon of the daemon, v4_2 §22.6 ("tray via NSStatusBar FFI"),
// §22.9 (one indicator: the readiness state).
//
// ── THE MAIN THREAD (open — the CI probe answers it) ───────────────────
//
// AppKit is used only inside blocks on the main dispatch queue
// (cleona_mactray.m). Whether the daemon's main thread serves that queue is
// NOT proven: Dart code after an `await` runs on a worker of the VM thread
// pool, and "an isolate is bound to no OS thread" (windows_tray_thread.dart,
// same reason). `start` therefore waits a bounded time and reports
// [kMacTrayMainQueueIdle] instead of hanging when the queue does not run.
// The step "Menu bar probe" in .github/workflows/ios-build.yml calls exactly
// this binding and prints the code.

/// Start codes of `cleona_mactray_start`. Must match cleona_mactray.h.
const int kMacTrayStarted = 1;
const int kMacTrayMainQueueIdle = 0;
const int kMacTrayAlreadyStarted = -1;
const int kMacTrayOnMainThread = -2;
const int kMacTrayItemFailed = -3;

/// How long `start` and `stop` wait for the main queue.
const int kMacTrayWaitMs = 3000;

/// One sentence per start code, for the daemon log and the CI probe.
String macTrayStartText(int code) => switch (code) {
      kMacTrayStarted => 'menu bar icon made on the main queue',
      kMacTrayMainQueueIdle =>
        'the main dispatch queue did not run within $kMacTrayWaitMs ms — '
            'no menu bar icon (the daemon\'s main thread serves no AppKit loop)',
      kMacTrayAlreadyStarted => 'menu bar icon already started',
      kMacTrayOnMainThread =>
        'called on the main thread — refused (waiting there would deadlock)',
      kMacTrayItemFailed => 'NSStatusBar returned no status item',
      _ => 'unknown start code $code',
    };

typedef MacTrayEventCallback = Void Function(Int32);

typedef _StartC = Int32 Function(
    Pointer<NativeFunction<MacTrayEventCallback>>, Int32);
typedef _StartDart = int Function(
    Pointer<NativeFunction<MacTrayEventCallback>>, int);
typedef _NoArgC = Int32 Function();
typedef _NoArgDart = int Function();
typedef _OneStrC = Int32 Function(Pointer<Utf8>);
typedef _OneStrDart = int Function(Pointer<Utf8>);
typedef _TwoStrC = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _TwoStrDart = int Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _StopC = Int32 Function(Int32);
typedef _StopDart = int Function(int);

/// The six entry points of `libcleona_mactray.dylib`.
class MacStatusBarLibrary {
  final _StartDart _start;
  final _NoArgDart _onMainThread;
  final _TwoStrDart _setIcon;
  final _OneStrDart _setTooltip;
  final _OneStrDart _setMenu;
  final _StopDart _stop;

  MacStatusBarLibrary._(DynamicLibrary lib)
      : _start =
            lib.lookupFunction<_StartC, _StartDart>('cleona_mactray_start'),
        _onMainThread = lib.lookupFunction<_NoArgC, _NoArgDart>(
            'cleona_mactray_on_main_thread'),
        _setIcon = lib
            .lookupFunction<_TwoStrC, _TwoStrDart>('cleona_mactray_set_icon'),
        _setTooltip = lib.lookupFunction<_OneStrC, _OneStrDart>(
            'cleona_mactray_set_tooltip'),
        _setMenu = lib
            .lookupFunction<_OneStrC, _OneStrDart>('cleona_mactray_set_menu'),
        _stop = lib.lookupFunction<_StopC, _StopDart>('cleona_mactray_stop');

  /// Opens `libcleona_mactray.dylib`: `Contents/Frameworks` of the running
  /// bundle first (the daemon lives in `Contents/MacOS/bin`, see
  /// [AppPaths.macFrameworksDir]), then [extraCandidates] (the CI probe
  /// passes the freshly built file), then the bare name. Throws a
  /// [StateError] naming every candidate when none opens.
  static MacStatusBarLibrary open({List<String> extraCandidates = const []}) {
    final candidates = <String>[];
    try {
      candidates.add('${AppPaths.macFrameworksDir}/libcleona_mactray.dylib');
    } catch (_) {
      // `Platform.resolvedExecutable` can throw in unusual embeddings.
    }
    candidates
      ..addAll(extraCandidates)
      ..add('libcleona_mactray.dylib');
    Object? lastError;
    for (final c in candidates) {
      try {
        return MacStatusBarLibrary._(DynamicLibrary.open(c));
      } catch (e) {
        lastError = e;
      }
    }
    throw StateError('libcleona_mactray.dylib not loadable. Tried: '
        '${candidates.join(", ")} — last: $lastError');
  }

  /// Makes the status item; one of the `kMacTray*` start codes.
  /// [onEvent] must stay open until [stop] returned true.
  int start(Pointer<NativeFunction<MacTrayEventCallback>> onEvent) =>
      _start(onEvent, kMacTrayWaitMs);

  /// Is the calling thread the process's main thread? (diagnostic)
  bool get calledOnMainThread => _onMainThread() != 0;

  bool setIcon(String pngPath, String description) =>
      _withStrings2(pngPath, description, _setIcon) != 0;

  bool setTooltip(String text) => _withString(text, _setTooltip) != 0;

  /// [spec] in the format of `trayMenuSpec` (native_tray_windows.dart).
  bool setMenu(String spec) => _withString(spec, _setMenu) != 0;

  /// Removes the status item. True when it is gone — only then may the
  /// callback given to [start] be closed.
  bool stop() => _stop(kMacTrayWaitMs) != 0;

  static int _withString(String s, _OneStrDart f) {
    final p = s.toNativeUtf8();
    try {
      return f(p);
    } finally {
      calloc.free(p);
    }
  }

  static int _withStrings2(String a, String b, _TwoStrDart f) {
    final pa = a.toNativeUtf8();
    final pb = b.toNativeUtf8();
    try {
      return f(pa, pb);
    } finally {
      calloc.free(pa);
      calloc.free(pb);
    }
  }
}
