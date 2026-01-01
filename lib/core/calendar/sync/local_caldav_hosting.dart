/// The local CalDAV server of ONE device (v4_2 §18.2): its setting, its
/// token, the identities on it and its life — for both hosts that run it.
///
/// ── WHO HOSTS IT ────────────────────────────────────────────────────────
///
/// - The daemon (Linux, Windows, macOS): read and write, as before S461.
/// - The app process on Android (S461, D-125 (5) "On Android, where
///   possible, also the local CalDAV server", E-22): READ-ONLY. §18.2 rules
///   out two-way Android sync — a CalDAV synchroniser on the phone writes
///   into `CalendarContract`, and a writable server would make every app
///   with `WRITE_CALENDAR` an editor of the end-to-end encrypted calendar.
///   The foreground service keeps the process, and with it the listener,
///   alive (§12.6). Not on iOS: a suspended app does not listen.
///
/// Until S461 these steps lay only in `service_daemon.dart`; one class now
/// serves both hosts, so there is one reader and one writer of the setting
/// (`caldav_server_setting.dart`) and one way to start and stop.
///
/// The listener stays on loopback, the token is compared in constant time,
/// the Host header is checked and bodies are capped (`caldav_server.dart`)
/// — unchanged by the host.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:cleona/core/calendar/sync/caldav_server.dart';
import 'package:cleona/core/calendar/sync/caldav_server_setting.dart';
import 'package:cleona/core/service/cleona_service.dart';

/// The server's view of one running identity [service].
CalDAVServerIdentity calDavIdentityOf(CleonaService service) =>
    CalDAVServerIdentity(
      fullNodeId: service.identity.userIdHex,
      displayName: service.displayName,
      calendar: service.calendarManager,
    );

class LocalCalDavHosting {
  /// The device's base directory; the setting lies in its device database.
  final String baseDir;

  /// The key of the device database (`hostKey(baseDir, masterSeed)`).
  /// Read only when the setting is read or written.
  final Uint8List Function() _key;

  /// The identities running on this device right now.
  final Iterable<CalDAVServerIdentity> Function() _identities;

  /// Serve without accepting changes (Android, §18.2).
  final bool readOnly;

  final void Function(String message) _info;
  final void Function(String message) _warn;

  CalDavServerSetting? _config;
  CalDAVServer? _server;

  LocalCalDavHosting({
    required this.baseDir,
    required Uint8List Function() key,
    required Iterable<CalDAVServerIdentity> Function() identities,
    required void Function(String message) info,
    required void Function(String message) warn,
    this.readOnly = false,
  })  : _key = key, // ignore: prefer_initializing_formals
        _identities = identities, // ignore: prefer_initializing_formals
        _info = info, // ignore: prefer_initializing_formals
        _warn = warn; // ignore: prefer_initializing_formals

  /// The setting; without a stored one, the default (off, no token).
  CalDavServerSetting get _setting => _config ??= calDavServerSettingLoad(
        baseDir,
        _key(),
        defaultPort: CalDAVServer.defaultPort,
        warn: _warn,
      );

  void _save() {
    final cfg = _config;
    if (cfg == null) return;
    calDavServerSettingStore(baseDir, _key(), cfg);
  }

  /// A random 32-hex-char token (128 bits of entropy).
  static String _newToken() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(16, (_) => rnd.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Start the server if the user switched it on; otherwise nothing.
  Future<void> start() async {
    final cfg = _setting;
    if (!cfg.enabled) {
      _info('Local CalDAV server: disabled');
      return;
    }
    if (cfg.token.isEmpty) {
      cfg.token = _newToken();
      _save();
    }
    final server = CalDAVServer(port: cfg.port, readOnly: readOnly);
    server.setToken(cfg.token);
    var count = 0;
    for (final id in _identities()) {
      server.registerIdentity(id);
      count++;
    }
    try {
      await server.start();
      _server = server;
      _info('Local CalDAV server enabled on '
          '127.0.0.1:${server.boundPort} with $count identities'
          '${readOnly ? ' (read-only)' : ''}');
    } catch (e) {
      _warn('Failed to start local CalDAV server on port ${cfg.port}: $e');
    }
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.stop();
  }

  /// An identity joined the device: its calendar is served at once.
  void identityAdded(CalDAVServerIdentity id) => _server?.registerIdentity(id);

  /// An identity left the device: its calendar is no longer served.
  void identityRemoved(String fullNodeId) =>
      _server?.unregisterIdentity(fullNodeId);

  /// Current state for the settings screen (also its URLs and the token —
  /// the screen never leaves the device).
  Map<String, dynamic> state() {
    final cfg = _setting;
    final server = _server;
    final running = server?.isRunning ?? false;
    final port = server?.boundPort ?? cfg.port;
    final identities = server?.identities
            .map((i) => {
                  'shortId': i.shortId,
                  'displayName': i.displayName,
                  'calendarUrl':
                      'http://127.0.0.1:$port/dav/calendars/${i.shortId}/default/',
                })
            .toList() ??
        [];
    return {
      'enabled': cfg.enabled,
      'running': running,
      'readOnly': readOnly,
      'port': port,
      'hasToken': cfg.token.isNotEmpty,
      'token': cfg.token,
      'baseUrl': 'http://127.0.0.1:$port/',
      'identities': identities,
    };
  }

  /// Switch the server on or off.
  Future<Map<String, dynamic>> setEnabled(bool enabled) async {
    final cfg = _setting;
    cfg.enabled = enabled;
    if (enabled && cfg.token.isEmpty) {
      cfg.token = _newToken();
    }
    _save();
    await stop();
    if (enabled) await start();
    return state();
  }

  /// A new token; a running server takes it without a restart.
  Future<Map<String, dynamic>> regenerateToken() async {
    final cfg = _setting;
    cfg.token = _newToken();
    _save();
    _server?.setToken(cfg.token);
    return state();
  }

  Future<Map<String, dynamic>> setPort(int port) async {
    if (port < 1024 || port > 65535) {
      throw ArgumentError('Port must be in 1024..65535');
    }
    _setting.port = port;
    _save();
    final server = _server;
    if (server != null) {
      try {
        await server.setPort(port);
      } catch (e) {
        _warn('Failed to rebind CalDAV server to port $port: $e');
      }
    }
    return state();
  }
}
