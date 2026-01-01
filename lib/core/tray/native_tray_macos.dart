import 'dart:ffi';
import 'dart:io';

import 'package:cleona/core/service/readiness_names.dart';
import 'package:cleona/core/tray/mac_status_bar.dart';
import 'package:cleona/core/tray/native_tray_windows.dart' show trayMenuSpec;
import 'package:cleona/core/tray/tray_status.dart';

// The macOS menu bar icon of the daemon (v4_2 §22.6 "tray via NSStatusBar
// FFI", §22.9). Same shape as the Windows tray (native_tray_windows.dart):
// this file keeps the texts, the menu content and the decisions; the native
// side (macos/cleona_mactray/, binding mac_status_bar.dart) owns every AppKit
// object and makes it on the main queue.
//
// The texts come exclusively from tray_status.dart (`trayStatusText`,
// `trayIdentityLineText`, `trayTitleText`, `trayTranslate('tray_menu_*')`),
// so the menu bar says in all 34 languages what the Linux and Windows trays
// say — no key of its own.
//
// OPEN (the CI probe answers it): whether the daemon's main thread serves the
// main dispatch queue. If it does not, `init` returns false with the reason
// in the log and the daemon runs without a menu bar icon, as before.

/// Menu identifiers — the same numbers as the Windows tray and
/// cleona_mactray.h `CLEONA_MACTRAY_EVENT_*`.
const int _idShow = 1001;
const int _idStop = 1002;
const int _idStart = 1003;
const int _idQuit = 1004;

class NativeTrayMacos {
  bool _initialized = false;
  MacStatusBarLibrary? _lib;
  NativeCallable<MacTrayEventCallback>? _events;
  void Function(String level, String msg)? _logger;

  void Function()? onShowWindow;
  void Function()? onStop;
  void Function()? onStart;
  void Function()? onQuit;

  String _baseIconPath = '';
  String _tooltipBasis = 'Cleona Chat';

  /// The EXISTING state images (PNG) next to the base icon, found once at
  /// start — the same search rule as Linux and Windows
  /// ([readinessIconSiblingPath]).
  final Map<String, String> _statePaths = {};

  /// What the menu bar SHOULD show — set before the `_initialized` check,
  /// for the same reason as `NativeTrayWindows.intendedTooltip`: so the
  /// statement can be checked without a Mac.
  String? intendedTooltip;
  String? intendedStateIcon;
  String? intendedMenu;
  TrayStatus? lastState;

  // Last values handed over — a state report without change hands over
  // nothing (`updateStatus` comes with every state change of the service).
  String? _iconSet;
  String? _tooltipSet;
  String? _menuSet;

  bool init({
    required String iconPath,
    String tooltip = 'Cleona Chat',
    void Function(String level, String msg)? logger,
  }) {
    _logger = logger;
    _tooltipBasis = tooltip;
    _baseIconPath = iconPath;
    _statePaths.clear();
    for (final state in kReadinessNames) {
      final path =
          readinessIconSiblingPath(iconPath, state, extension: 'png');
      if (path != null && File(path).existsSync()) {
        _statePaths[state] = path;
      }
    }
    if (_initialized) return true;

    try {
      final lib = MacStatusBarLibrary.open();
      final events = NativeCallable<MacTrayEventCallback>.listener(_onEvent);
      // The icon must not keep the daemon alive (same as Windows).
      events.keepIsolateAlive = false;
      _lib = lib;
      _events = events;
      final onMain = lib.calledOnMainThread;
      final code = lib.start(events.nativeFunction);
      _logger?.call(code == kMacTrayStarted ? 'info' : 'warn',
          'Menu bar: ${macTrayStartText(code)} (start code $code, '
          'called on main thread: $onMain)');
      if (code != kMacTrayStarted) {
        // Nothing was made, so the callback is not held by the native side.
        _lib = null;
        _events = null;
        events.close();
        return false;
      }
      if (_statePaths.isEmpty) {
        _logger?.call(
            'warn',
            'none of the three state icons (conn_*.png) lies next to '
            '"$iconPath" — the menu bar icon stays fixed, the state travels '
            'only as text (§22.9).');
      } else {
        _logger?.call('info',
            'State icons: ${_statePaths.length} of ${kReadinessNames.length}');
      }
      _initialized = true;
      return true;
    } catch (e) {
      _logger?.call('warn', 'NativeTrayMacos init failed: $e');
      _stopNative();
      return false;
    }
  }

  /// Readiness state, counter and identities to the menu bar (§22.9):
  /// the image carries the state, the hover text carries name, counter and
  /// state, the menu carries the state line, one greyed line per identity
  /// and the commands.
  void updateStatus(TrayStatus status, String basisName, String localeCode) {
    final basis = basisName.isEmpty ? _tooltipBasis : basisName;
    final tooltip = trayTitleText(basis, status, localeCode);
    final menu = trayMenuSpec(
      statusLine: trayStatusText(status, localeCode),
      identityLines: [
        for (final z in status.identities) trayIdentityLineText(z, localeCode)
      ],
      serviceRunning: status.serviceRunning,
      localeCode: localeCode,
    );
    final icon = _baseIconPath.isEmpty
        ? null
        : (_statePaths[status.readiness] ?? _baseIconPath);
    lastState = status;
    intendedTooltip = tooltip;
    intendedMenu = menu;
    intendedStateIcon = icon;
    final lib = _lib;
    if (!_initialized || lib == null) return;

    if (icon != null && icon != _iconSet) {
      final description =
          trayTranslate(readinessKey(status.readiness), localeCode);
      if (lib.setIcon(icon, description)) _iconSet = icon;
    }
    if (tooltip != _tooltipSet && lib.setTooltip(tooltip)) {
      _tooltipSet = tooltip;
    }
    if (menu != _menuSet && lib.setMenu(menu)) {
      _menuSet = menu;
    }
  }

  /// Forgets what was handed over, so the next [updateStatus] hands
  /// everything over again (language change: the image description is
  /// language-bound, the path is not).
  void resetHandedOver() {
    _iconSet = null;
    _tooltipSet = null;
    _menuSet = null;
  }

  /// A chosen menu item, delivered on this isolate by the
  /// `NativeCallable.listener`.
  void _onEvent(int event) {
    switch (event) {
      case _idShow:
        onShowWindow?.call();
      case _idStop:
        onStop?.call();
      case _idStart:
        onStart?.call();
      case _idQuit:
        onQuit?.call();
    }
  }

  /// Removes the status item and only then closes the callback. If the
  /// main queue does not remove it within the wait, the callback stays open
  /// — the native side may still call it.
  void _stopNative() {
    final lib = _lib;
    final events = _events;
    _lib = null;
    _events = null;
    var ended = true;
    if (lib != null) {
      try {
        ended = lib.stop();
      } catch (_) {
        ended = false;
      }
    }
    if (events == null) return;
    if (ended) {
      events.close();
    } else {
      _logger?.call('warn',
          'The menu bar icon was not removed within $kMacTrayWaitMs ms; '
          'its event callback stays open.');
    }
  }

  void dispose() {
    _stopNative();
    resetHandedOver();
    _initialized = false;
  }
}
