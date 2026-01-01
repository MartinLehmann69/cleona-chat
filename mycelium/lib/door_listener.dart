/// The door's listener — TCP 443, TLS 1.3, WebSocket, the door proof
/// (S428 "Ja, leise Tür auf 443"; S457 E-17 A-F1 a, A-F3 a; draft
/// `berichte/S457-VORLAGE-443-VOLL.md` part A §3 "Wer lauscht").
///
/// ── WHAT A CONNECTION SEES ────────────────────────────────────────────────
///
/// 1. TLS with the door's self-signed certificate (`door_certificate.dart`).
///    A handshake that fails ends without an application byte.
/// 2. An HTTP request. Anything but a WebSocket upgrade is closed without a
///    byte (the socket is taken from the HTTP server and destroyed) — no
///    status line, no `Server`, nothing a scanner could read as a service.
/// 3. The upgrade answer (101), written here by hand so that this side keeps
///    the socket and can end it without a close frame.
/// 4. The first WebSocket message must be the door proof (`door_proof.dart`)
///    within 5 s (as E-83 waits for a first packet); otherwise the socket is
///    destroyed, again without a byte. Who probes blindly learns "a TLS
///    server that speaks WebSocket" — the price A-F1 a accepted.
/// 5. Then the tunnel belongs to [DoorRoute]: one packet per message, the
///    same 1200-B packets as on UDP. The caller is a counterpart like any
///    other, without privileges.
///
/// ── THE PORT ─────────────────────────────────────────────────────────────
///
/// [kDoorPort] itself. Where the system refuses it (Linux without the
/// one-time rule of E-64), [open] returns `null` and says why; the node is
/// then no door. A port of its own, not the HTTP listener of §26.6.5 — no
/// four-byte switch needed.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/door_certificate.dart' show DoorCertificate;
import 'package:mycelium/door_entry.dart' show kDoorPort;
import 'package:mycelium/door_proof.dart';
import 'package:mycelium/door_route.dart';

class DoorListener {
  final HttpServer _server;
  final DoorRoute _route;
  final DoorProofCheck _check;
  final void Function(String)? _report;

  /// Connections closed without a valid proof — for probes and the log.
  int refused = 0;

  /// Tunnels admitted.
  int admitted = 0;

  /// Set by [close]: no request is admitted after it.
  bool _closed = false;

  DoorListener._(this._server, this._route, this._check, this._report);

  /// The port really bound ([kDoorPort] in operation, any for probes).
  int get port => _server.port;

  /// Binds [port] (default [kDoorPort]) on every address with [certificate]
  /// and takes tunnels into [route] that prove [key]. `null` when the port
  /// cannot be bound — the reason goes to [report].
  static Future<DoorListener?> open(DoorRoute route, Uint8List key,
      DoorCertificate certificate,
      {int port = kDoorPort,
      InternetAddress? address,
      void Function(String)? report}) async {
    final ctx = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(certificate.certificate))
      ..usePrivateKeyBytes(utf8.encode(certificate.key));
    HttpServer? s;
    for (final a in address != null
        ? [address]
        : [InternetAddress.anyIPv6, InternetAddress.anyIPv4]) {
      try {
        s = await HttpServer.bindSecure(a, port, ctx, v6Only: false);
        break;
      } on SocketException catch (e) {
        report?.call('Door: TCP $port on ${a.address} not bound ($e)');
      }
    }
    if (s == null) return null;
    s
      ..serverHeader = null
      ..autoCompress = false
      ..idleTimeout = const Duration(seconds: 5);
    final d = DoorListener._(s, route, DoorProofCheck(key), report);
    s.listen(d._request, onError: (Object e) => report?.call('Door: $e'));
    report?.call('Door: listening on TCP ${s.port}');
    return d;
  }

  Future<void> _request(HttpRequest r) async {
    final info = r.connectionInfo;
    final wsKey = r.headers.value('sec-websocket-key');
    final upgrade = WebSocketTransformer.isUpgradeRequest(r);
    final Socket raw;
    try {
      raw = await r.response.detachSocket(writeHeaders: false);
    } on Object {
      return;
    }
    // A request already detaching when the listener closed is out of the
    // server's reach (`HttpServer.close` skips detached connections) and
    // would join the route after [DoorRoute.closeAdmitted] ran.
    if (_closed) {
      raw.destroy();
      return;
    }
    if (!upgrade || wsKey == null || info == null) {
      refused++;
      raw.destroy();
      return;
    }
    raw.add(ascii.encode('HTTP/1.1 101 Switching Protocols\r\n'
        'Upgrade: websocket\r\nConnection: Upgrade\r\n'
        'Sec-WebSocket-Accept: ${webSocketAccept(wsKey)}\r\n\r\n'));
    final ws = WebSocket.fromUpgradedSocket(raw, serverSide: true);
    var proven = false;
    final ok = _route.attach(ws, info.remoteAddress, info.remotePort,
        raw: raw,
        gate: (first) {
          proven = _check.check(first);
          if (proven) admitted++;
          return proven;
        },
        onEnd: () {
          if (!proven) refused++;
        });
    if (!ok) {
      refused++;
      raw.destroy();
      _report?.call('Door: tunnel refused — ${_route.count} stand already');
    }
  }

  /// Closes the listener; the tunnels it admitted are detached sockets that
  /// this does not reach — [DoorRoute.closeAdmitted] ends them when the node
  /// stops being a door, [DoorRoute.closeAll] on stop. A request still
  /// detaching is ended without a byte ([_closed]).
  Future<void> close() {
    _closed = true;
    return _server.close(force: true);
  }
}

/// `Sec-WebSocket-Accept` for [key] (RFC 6455 §4.2.2): base64 of the SHA-1
/// over the key and the fixed GUID.
String webSocketAccept(String key) => base64.encode(
    sha1Digest(ascii.encode('${key.trim()}258EAFA5-E914-47DA-95CA-C5AB0DC85B11')));

/// SHA-1 (FIPS 180-4) — only where a standard fixes it: the upgrade answer
/// above (RFC 6455) and STUN's MESSAGE-INTEGRITY (RFC 8489, HMAC-SHA1,
/// `webrtc_door_ice.dart`); nothing relies on it for secrecy.
Uint8List sha1Digest(List<int> message) {
  final ml = message.length * 8;
  final m = [...message, 128];
  while (m.length % 64 != 56) {
    m.add(0);
  }
  for (var i = 7; i >= 0; i--) {
    m.add((ml >> (8 * i)) & 255);
  }
  var h0 = 1732584193, h1 = 4023233417, h2 = 2562383102;
  var h3 = 271733878, h4 = 3285377520;
  int rotl(int x, int n) => ((x << n) | (x >> (32 - n))) & 4294967295;
  final w = List.filled(80, 0);
  for (var c = 0; c < m.length; c += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = (m[c + 4 * i] << 24) |
          (m[c + 4 * i + 1] << 16) |
          (m[c + 4 * i + 2] << 8) |
          m[c + 4 * i + 3];
    }
    for (var i = 16; i < 80; i++) {
      w[i] = rotl(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
    }
    var a = h0, b = h1, cc = h2, d = h3, e = h4;
    for (var i = 0; i < 80; i++) {
      final int f, k;
      if (i < 20) {
        f = (b & cc) | ((~b & 4294967295) & d);
        k = 1518500249;
      } else if (i < 40) {
        f = b ^ cc ^ d;
        k = 1859775393;
      } else if (i < 60) {
        f = (b & cc) | (b & d) | (cc & d);
        k = 2400959708;
      } else {
        f = b ^ cc ^ d;
        k = 3395469782;
      }
      final t = (rotl(a, 5) + f + e + k + w[i]) & 4294967295;
      e = d;
      d = cc;
      cc = rotl(b, 30);
      b = a;
      a = t;
    }
    h0 = (h0 + a) & 4294967295;
    h1 = (h1 + b) & 4294967295;
    h2 = (h2 + cc) & 4294967295;
    h3 = (h3 + d) & 4294967295;
    h4 = (h4 + e) & 4294967295;
  }
  final out = Uint8List(20);
  for (var i = 0; i < 5; i++) {
    final v = [h0, h1, h2, h3, h4][i];
    out[4 * i] = (v >> 24) & 255;
    out[4 * i + 1] = (v >> 16) & 255;
    out[4 * i + 2] = (v >> 8) & 255;
    out[4 * i + 3] = v & 255;
  }
  return out;
}

/// Whether another service already answers on TCP [port] of this host
/// (owner S457 E-31: a door is offered only where it breaks nothing else).
/// Asked over loopback only — no packet leaves the host (working rule 5) —
/// for IPv4 and IPv6. A connection that is accepted means a listener; a
/// refusal or no answer within [within] means none. Loopback is not
/// touched by the package's kernel redirect (prerouting only), so a web
/// server on 443 is seen even where the door would listen on another port.
Future<bool> doorPortTaken(int port,
    {Duration within = const Duration(seconds: 1)}) async {
  for (final a in [InternetAddress.loopbackIPv4, InternetAddress.loopbackIPv6]) {
    try {
      final s = await Socket.connect(a, port, timeout: within);
      s.destroy();
      return true;
    } on Object {
      // Refused, unreachable or no IPv6 loopback: nobody on this family.
    }
  }
  return false;
}
