/// The way out of a caller — what the platform names for a URL and the
/// `CONNECT ip:443` through it, written out here so that the login can be
/// one the platform answers (S457 E-17 A; draft
/// `berichte/S457-VORLAGE-443-VOLL.md` part A §3; E-66).
///
/// ── WHO NAMES THE WAY (E-66 rule 1) ─────────────────────────────────────
///
/// The platform: `lib/core/link_io/system_proxy.dart` reads it (Windows
/// WinHTTP with its own WPAD/PAC, macOS/iOS CFNetwork with its own PAC
/// evaluation, Android `ProxySelector`, elsewhere the environment) and hands
/// a [DoorProxyResolve] to `HostDoor.proxyFor`. This file finds no proxy by
/// itself and runs no PAC script.
///
/// ── THE LOGIN ────────────────────────────────────────────────────────────
///
/// A proxy that answers 407 gets, in this order: `Basic` when the platform
/// named a user with the proxy ([DoorProxy.user]), else the answer of the
/// platform's login ([DoorProxy.login] — Negotiate/NTLM through SSPI on
/// Windows, `lib/core/link_io/sspi_proxy_login.dart`). Neither: the tunnel
/// ends with the status and the schemes the proxy offered (E-66 rule 2); a
/// login of Cleona's own (a password asked from the user) is not built.
///
/// ── WHAT GOES OUT ────────────────────────────────────────────────────────
///
/// `CONNECT <ip>:<port>`, `Host`, `Proxy-Connection: keep-alive` (NTLM binds
/// its legs to the one connection) and, on a later leg, `Proxy-Authorization`.
/// No `User-Agent`. Nothing is read past the proxy's answer: the socket goes
/// to TLS untouched (`door_caller.dart`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// The platform's answer to a 407 — one object per tunnel, closed when the
/// tunnel stands or ends.
abstract interface class DoorProxyLogin {
  /// The `Proxy-Authorization` value for the `Proxy-Authenticate` values of
  /// a 407, `null` when the platform has none for them.
  String? answer(List<String> challenges);

  /// Frees what the platform holds for this login.
  void close();
}

/// One way out the platform names: direct, or an HTTP proxy.
final class DoorProxy {
  /// `null`: direct.
  final String? host;
  final int port;

  /// A user the platform names together with the proxy (`user:pass@` in the
  /// environment, the user name of a CFNetwork proxy) — spoken as `Basic`.
  final String? user;
  final String? password;

  /// The platform's login for Negotiate/NTLM, made per tunnel.
  final DoorProxyLogin Function()? login;

  const DoorProxy.direct()
      : host = null,
        port = 0,
        user = null,
        password = null,
        login = null;

  const DoorProxy(String this.host, this.port,
      {this.user, this.password, this.login});

  bool get direct => host == null;

  /// Without the user and the password — this goes to the log.
  @override
  String toString() =>
      direct ? 'DIRECT' : 'PROXY ${_hostText(host!)}:$port';
}

/// The ways the platform names for a URL, in its order; empty means direct.
typedef DoorProxyResolve = Future<List<DoorProxy>> Function(Uri url);

/// A proxy refused the tunnel — the status and the schemes it offered, the
/// cause E-66 rule 2 asks to be named.
final class DoorProxyRefused implements Exception {
  final int status;
  final List<String> schemes;
  const DoorProxyRefused(this.status, this.schemes);
  @override
  String toString() => 'proxy answered $status'
      '${schemes.isEmpty ? '' : ' (login offered: ${schemes.join(', ')})'}';
}

/// How many 407 answers one tunnel may take: Basic needs one, Negotiate and
/// NTLM two (RFC 4559, MS-NTHT); one more is a loop.
const int kDoorProxyLegs = 3;

/// The largest proxy answer head read — a proxy answer is a few hundred
/// bytes; more is no proxy.
const int kDoorProxyHeadAtMost = 16384;

/// The ways of a `findProxy` answer (`"PROXY host:port; DIRECT"`, the form
/// of [HttpClient.findProxy]); `SOCKS` and the unknown are skipped.
List<DoorProxy> doorProxiesParse(String answer) {
  final out = <DoorProxy>[];
  for (final raw in answer.split(';')) {
    final s = raw.trim();
    if (s.isEmpty) continue;
    final up = s.toUpperCase();
    if (up == 'DIRECT') {
      out.add(const DoorProxy.direct());
    } else if (up.startsWith('PROXY ')) {
      final p = doorProxyParseOne(s.substring(6));
      if (p != null) out.add(p);
    }
  }
  return out;
}

/// One proxy in the forms the platforms write it: `host:port`,
/// `http://user:pass@host:port/`, `[v6]:port`. [defaultPort] when none is
/// named. `null` when it is no proxy.
DoorProxy? doorProxyParseOne(String text,
    {int defaultPort = 80, DoorProxyLogin Function()? login}) {
  var rest = text.trim();
  final scheme = rest.indexOf('://');
  if (scheme >= 0) {
    final name = rest.substring(0, scheme).toLowerCase();
    if (name != 'http' && name != 'https') return null; // socks and the rest
    rest = rest.substring(scheme + 3);
  }
  final slash = rest.indexOf('/');
  if (slash >= 0) rest = rest.substring(0, slash);
  String? user;
  String? password;
  final at = rest.lastIndexOf('@');
  if (at >= 0) {
    final info = rest.substring(0, at);
    rest = rest.substring(at + 1);
    final c = info.indexOf(':');
    try {
      user = Uri.decodeComponent(c < 0 ? info : info.substring(0, c));
      password = c < 0 ? '' : Uri.decodeComponent(info.substring(c + 1));
    } on Object {
      return null;
    }
  }
  String host;
  var port = defaultPort;
  if (rest.startsWith('[')) {
    final close = rest.indexOf(']');
    if (close < 0) return null;
    host = rest.substring(1, close);
    final after = rest.substring(close + 1);
    if (after.startsWith(':')) {
      final p = int.tryParse(after.substring(1));
      if (p == null) return null;
      port = p;
    } else if (after.isNotEmpty) {
      return null;
    }
  } else {
    final c = rest.indexOf(':');
    if (c >= 0 && c == rest.lastIndexOf(':')) {
      final p = int.tryParse(rest.substring(c + 1));
      if (p == null) return null;
      host = rest.substring(0, c);
      port = p;
    } else {
      host = rest;
    }
  }
  if (host.isEmpty || port < 1 || port > 65535) return null;
  return DoorProxy(host, port,
      user: user == null || user.isEmpty ? null : user,
      password: password,
      login: login);
}

/// Opens TCP to [target] (`ip:port`, `[v6]:port`) through [proxy] with
/// `CONNECT`. The socket returned stands at [target]; nothing past the
/// proxy's answer has been read, and its stream is paused so that
/// `SecureSocket.secure` takes it over. Throws [DoorProxyRefused] on a
/// refusal, a [SocketException] or [TimeoutException] otherwise.
Future<Socket> doorProxyConnect(DoorProxy proxy, String target,
    {required Duration within}) async {
  final login = proxy.login?.call();
  Socket? s;
  _Reader? r;
  var basicSent = false;
  String? auth;
  try {
    for (var leg = 0;; leg++) {
      if (s == null) {
        s = await Socket.connect(proxy.host!, proxy.port, timeout: within);
        r = _Reader(s);
      }
      s.add(ascii.encode('CONNECT $target HTTP/1.1\r\nHost: $target\r\n'
          '${auth == null ? '' : 'Proxy-Authorization: $auth\r\n'}'
          'Proxy-Connection: keep-alive\r\n\r\n'));
      final a = await r!.answer().timeout(within);
      if (a.status >= 200 && a.status < 300) {
        r.handOver();
        final out = s;
        s = null;
        return out;
      }
      final offered = a.values('proxy-authenticate');
      final schemes = [for (final c in offered) c.split(' ').first];
      if (a.status != 407 || leg >= kDoorProxyLegs) {
        throw DoorProxyRefused(a.status, schemes);
      }
      final basic = proxy.user != null &&
          !basicSent &&
          schemes.any((x) => x.toLowerCase() == 'basic');
      if (basic) {
        basicSent = true;
        auth = 'Basic ${base64.encode(utf8.encode(
            '${proxy.user}:${proxy.password ?? ''}'))}';
      } else {
        auth = login?.answer(offered);
      }
      if (auth == null) throw DoorProxyRefused(407, schemes);
      if (a.closes) {
        r.cancel();
        s.destroy();
        s = null;
      }
    }
  } finally {
    r?.cancel();
    s?.destroy();
    login?.close();
  }
}

String _hostText(String host) => host.contains(':') ? '[$host]' : host;

final class _Answer {
  final int status;
  final Map<String, List<String>> _headers;
  final bool closes;
  _Answer(this.status, this._headers, this.closes);
  List<String> values(String name) => _headers[name] ?? const [];
}

/// Reads proxy answers off a socket and hands the socket over untouched.
final class _Reader {
  final List<int> _buf = [];
  late final StreamSubscription<Uint8List> _sub;
  Completer<void>? _more;
  bool _done = false;
  bool _handed = false;
  Object? _error;

  _Reader(Socket s) {
    _sub = s.listen((d) {
      _buf.addAll(d);
      _wake();
    }, onError: (Object e) {
      _error = e;
      _wake();
    }, onDone: () {
      _done = true;
      _wake();
    });
  }

  void _wake() {
    final c = _more;
    _more = null;
    c?.complete();
  }

  Future<void> _wait() async {
    final e = _error;
    if (e != null) throw e;
    if (_done) throw const SocketException('the proxy closed the connection');
    await (_more = Completer<void>()).future;
  }

  int _headEnd() {
    for (var i = 0; i + 3 < _buf.length; i++) {
      if (_buf[i] == 13 &&
          _buf[i + 1] == 10 &&
          _buf[i + 2] == 13 &&
          _buf[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  Future<_Answer> answer() async {
    int end;
    while ((end = _headEnd()) < 0) {
      if (_buf.length > kDoorProxyHeadAtMost) {
        throw const SocketException('the proxy answer has no end');
      }
      await _wait();
    }
    final lines = latin1.decode(_buf.sublist(0, end)).split('\r\n');
    _buf.removeRange(0, end + 4);
    final first = lines.first.split(' ');
    final status = first.length > 1 ? int.tryParse(first[1]) : null;
    if (status == null || !first[0].startsWith('HTTP/')) {
      throw const SocketException('no HTTP answer from the proxy');
    }
    final headers = <String, List<String>>{};
    for (final l in lines.skip(1)) {
      final c = l.indexOf(':');
      if (c <= 0) continue;
      (headers[l.substring(0, c).trim().toLowerCase()] ??= [])
          .add(l.substring(c + 1).trim());
    }
    String one(String n) => (headers[n] ?? const []).join(',').toLowerCase();
    var closes = one('connection').contains('close') ||
        one('proxy-connection').contains('close') ||
        (first[0] == 'HTTP/1.0' &&
            !one('connection').contains('keep-alive') &&
            !one('proxy-connection').contains('keep-alive'));
    // RFC 9110 §9.3.6: a 2xx to CONNECT has no content.
    if (status < 200 || status >= 300) {
      if (one('transfer-encoding').contains('chunked')) {
        closes = true; // the body is not read; the connection is not reused
      } else {
        final length = int.tryParse(one('content-length')) ?? 0;
        while (_buf.length < length && !_done && _error == null) {
          await _wait();
        }
        if (_buf.length < length) closes = true;
        _buf.removeRange(0, length < _buf.length ? length : _buf.length);
      }
    }
    return _Answer(status, headers, closes);
  }

  /// The tunnel stands: nothing may have come past the answer, and the
  /// stream is paused — its raw subscription goes to TLS.
  void handOver() {
    if (_buf.isNotEmpty) {
      throw const SocketException('bytes after the proxy answer');
    }
    _handed = true;
    _sub.pause();
  }

  void cancel() {
    if (!_handed) unawaited(_sub.cancel());
  }
}
