/// The WebRTC door's listener — its own UDP port, the gate, one session of
/// the stack per admitted caller, the door proof in the data channel (D-176
/// (2); S461 E-24 "g-14 b, g-13 a"; build plan
/// `berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md` 1.3, 1.4).
///
/// ── WHAT A DATAGRAM SEES ─────────────────────────────────────────────────
///
/// 1. The gate (`webrtc_door_ice.dart`): from a source without a session
///    only a STUN Binding request keyed under the derived door password
///    passes; everything else is dropped without a byte back.
/// 2. An admitted source gets a session of the stack (ICE controlled, DTLS
///    server with the door's certificate). From then on its datagrams go to
///    that session; the stack answers its checks, shakes hands and opens the
///    data channel, and keeps its consent checks on its own clock while the
///    session stands (G-13 a).
/// 3. The first data channel message must be the door proof under the
///    domain `cleona-door-webrtc-1` within 5 s; otherwise the session ends.
/// 4. Then the tunnel belongs to [WebrtcDoorRoute]: one 1,200-B packet per
///    message, a counterpart like any other, without privileges.
///
/// ── THE PORT (G-14 b) ────────────────────────────────────────────────────
///
/// The door's own UDP port from `webrtc_door_store.dart`, never the data
/// port: the data port stays 1,200-B uniform (§5.6). It is bound on every
/// address; where it does not bind, [open] returns `null` and says why.
/// Bound WITHOUT reuseAddress (S462 RCA, as `wire_port.dart` S413): with it,
/// a second socket that sets it too shares the number without any error —
/// the counter-probe of `smoke_webrtc_door_native` 4.5 bound beside a
/// listening door — so "drawn anew only when it does not bind" (§11.6a) never
/// saw a holder. [bindAgain] waits out a socket of this process still closing.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/door_proof.dart';
import 'package:mycelium/door_route.dart' show kDoorTunnelsAtMost;
import 'package:mycelium/webrtc_door_ice.dart';
import 'package:mycelium/webrtc_door_meter.dart';
import 'package:mycelium/webrtc_door_route.dart';
import 'package:mycelium/webrtc_door_session.dart';
import 'package:mycelium/wire_port.dart' show bindAgain;
import 'package:mycelium/wire_target.dart' show asAddressKind;

class WebrtcDoorListener {
  final RawDatagramSocket _socket;
  final WebrtcDoorRoute _route;
  final WebrtcIceGate _gate;
  final DoorProofCheck _check;
  final WebrtcDoorSessionOpen _open;
  final ({String certificate, String key}) _certificate;
  final void Function(String)? _report;
  final Map<String, WebrtcDoorSession> _sessions = {};
  final Map<String, WebrtcDoorMeter> _meters = {};

  /// Datagrams dropped at the gate, sessions refused (full), tunnels
  /// admitted — for probes and the log.
  int dropped = 0, refused = 0, admitted = 0;

  WebrtcDoorListener._(this._socket, this._route, this._gate, this._check,
      this._open, this._certificate, this._report);

  /// The port really bound.
  int get port => _socket.port;

  /// Binds UDP [port] on every address and takes tunnels into [route] that
  /// prove [key]. `null` when the port cannot be bound.
  static Future<WebrtcDoorListener?> open(
      WebrtcDoorRoute route,
      Uint8List key,
      ({String certificate, String key}) certificate,
      WebrtcDoorSessionOpen sessionOpen,
      {required int port,
      InternetAddress? address,
      void Function(String)? report}) async {
    RawDatagramSocket? s;
    for (final a in address != null
        ? [address]
        : [InternetAddress.anyIPv6, InternetAddress.anyIPv4]) {
      try {
        s = await bindAgain(
            () => RawDatagramSocket.bind(a, port, reuseAddress: false));
        break;
      } on SocketException catch (e) {
        report?.call('WebRTC door: UDP $port on ${a.address} not bound ($e)');
      }
    }
    if (s == null) return null;
    final d = WebrtcDoorListener._(
        s,
        route,
        WebrtcIceGate(key),
        DoorProofCheck(key, domain: kWebrtcDoorProofDomain),
        sessionOpen,
        certificate,
        report);
    s.listen(d._event, onError: (Object e) => report?.call('WebRTC door: $e'));
    report?.call('WebRTC door: listening on UDP ${s.port}');
    return d;
  }

  void _event(RawSocketEvent e) {
    if (e != RawSocketEvent.read) return;
    Datagram? g;
    while ((g = _socket.receive()) != null) {
      _datagram(g!);
    }
  }

  void _datagram(Datagram g) {
    final from = asAddressKind(g.address);
    final k = WebrtcDoorRoute.keyOf(from, g.port);
    final v = _gate.check(g.data, k);
    switch (v.verdict) {
      case WebrtcGateVerdict.drop:
        dropped++;
        return;
      case WebrtcGateVerdict.pass:
        _meters[k]?.inbound(g.data);
        _sessions[k]?.input(g.data);
        return;
      case WebrtcGateVerdict.admit:
        final s = _sessions[k] ?? _sessionOpen(from, g.port, k, v.credentials!);
        if (s != null) _meters[k]?.inbound(g.data);
        s?.input(g.data);
    }
  }

  WebrtcDoorSession? _sessionOpen(
      InternetAddress from, int fromPort, String k, WebrtcIceCredentials c) {
    if (_sessions.length >= kDoorTunnelsAtMost) {
      refused++;
      return null;
    }
    void Function(Uint8List)? toRoute;
    var proven = false;
    // S462 measurement (`webrtc_door_meter.dart`): written once at the end.
    final meter = WebrtcDoorMeter('door', k);
    final s = _open(
      door: true,
      localUfrag: c.doorUfrag,
      localPwd: c.doorPwd,
      remoteUfrag: c.callerUfrag,
      remotePwd: c.callerPwd,
      localAddress: '${_socket.address.address}:${_socket.port}',
      remoteAddress: '${from.address}:$fromPort',
      certificate: _certificate.certificate,
      key: _certificate.key,
      events: (
        out: (d) {
          meter.out(d);
          try {
            _socket.send(d, from, fromPort);
          } on Object catch (e) {
            _report?.call('WebRTC door: send to $k failed ($e)');
          }
        },
        message: (m) => toRoute?.call(m),
        opened: () {},
        closed: () => _closed(k),
      ),
    );
    if (s == null) {
      refused++;
      return null;
    }
    toRoute = _route.attach(s, from, fromPort, gate: (first) {
      proven = _check.check(first);
      if (proven) admitted++;
      return proven;
    }, onEnd: () {
      _sessions.remove(k);
      _gate.forget(k);
      _meterEnd(k);
    });
    if (toRoute == null) {
      refused++;
      s.close();
      _report?.call('WebRTC door: tunnel refused — ${_route.held} stand');
      return null;
    }
    _sessions[k] = s;
    _meters[k] = meter;
    _gate.admit(k);
    return s;
  }

  void _closed(String k) {
    _sessions.remove(k);
    _gate.forget(k);
    _route.end(k);
    _meterEnd(k);
  }

  /// The measurement line of [k]'s tunnel, once (`webrtc_door_meter.dart`).
  void _meterEnd(String k) => _meters.remove(k)?.end(_report);

  /// Closes the socket; every session ends with it.
  Future<void> close() async {
    for (final k in [..._sessions.keys]) {
      final s = _sessions.remove(k);
      _gate.forget(k);
      _route.end(k);
      s?.close();
      _meterEnd(k);
    }
    _socket.close();
  }
}
