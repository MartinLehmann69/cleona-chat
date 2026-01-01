/// The caller's side of a WebRTC door — a UDP socket of its own, a session
/// of the stack (ICE controlling, DTLS client), the door proof as the first
/// data channel message (D-176 (2): "the caller building the session from
/// the entry … and proving the door key in its first message").
///
/// ── NO WAY OUT BUT THE DIRECT ONE ─────────────────────────────────────────
///
/// No proxy carries UDP: a caller reaches a WebRTC door directly or not at
/// all. Where only a proxy leads out, the door on 443 is the way.
///
/// ── WHAT GOES OUT ─────────────────────────────────────────────────────────
///
/// What a browser sends to a peer whose candidate it knows: ICE checks under
/// the credentials of `webrtc_door_ice.dart`, the DTLS 1.2 handshake, the
/// data channel. No signalling, no STUN server, no broker. The door's
/// certificate is checked against the fingerprint of the entry.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/door_proof.dart';
import 'package:mycelium/webrtc_door_entry.dart';
import 'package:mycelium/webrtc_door_ice.dart';
import 'package:mycelium/webrtc_door_meter.dart';
import 'package:mycelium/webrtc_door_route.dart';
import 'package:mycelium/webrtc_door_session.dart';
import 'package:mycelium/wire_target.dart' show asAddressKind;

/// How long a knock may take — ICE, DTLS and the data channel together.
const Duration kWebrtcKnockWithin = Duration(seconds: 15);

/// Knocks at [door] and, when its data channel opens, hands the tunnel to
/// [route] under the door's address and port. `true` when the tunnel
/// stands. Never throws.
Future<bool> webrtcDoorKnock(
    WebrtcDoorRoute route, WebrtcDoorEntry door, WebrtcDoorSessionOpen open,
    {Duration within = kWebrtcKnockWithin,
    void Function()? onEnd,
    void Function(String)? report}) async {
  final ip = asAddressKind(InternetAddress.fromRawAddress(door.address.address));
  final port = door.address.port;
  route.doorEndpoint(ip, port);
  if (route.has(ip, port)) return true;
  RawDatagramSocket? socket;
  WebrtcDoorSession? session;
  final ready = Completer<bool>();
  try {
    socket = await RawDatagramSocket.bind(
        ip.type == InternetAddressType.IPv6
            ? InternetAddress.anyIPv6
            : InternetAddress.anyIPv4,
        0);
    final s = socket;
    // S462 measurement (`webrtc_door_meter.dart`): written once at the end.
    final meter = WebrtcDoorMeter('caller', '${ip.address}:$port');
    final c = webrtcIceCredentials(door.key, webrtcCallerUfragDraw());
    void Function(Uint8List)? toRoute;
    session = open(
      door: false,
      localUfrag: c.callerUfrag,
      localPwd: c.callerPwd,
      remoteUfrag: c.doorUfrag,
      remotePwd: c.doorPwd,
      localAddress: '${s.address.address}:${s.port}',
      remoteAddress: '${ip.address}:$port',
      remoteFingerprint: door.fingerprint,
      events: (
        out: (d) {
          meter.out(d);
          try {
            s.send(d, ip, port);
          } on Object catch (e) {
            report?.call('WebRTC door: send to $door failed ($e)');
          }
        },
        message: (m) => toRoute?.call(m),
        opened: () {
          if (!ready.isCompleted) ready.complete(true);
        },
        closed: () {
          if (!ready.isCompleted) ready.complete(false);
          route.end(WebrtcDoorRoute.keyOf(ip, port));
          s.close();
          meter.end(report);
        },
      ),
    );
    if (session == null) {
      s.close();
      return false;
    }
    final sess = session;
    s.listen((e) {
      if (e != RawSocketEvent.read) return;
      Datagram? g;
      while ((g = s.receive()) != null) {
        // Only the door's own address and port: nothing else reaches the
        // stack through this socket.
        if (g!.port == port && asAddressKind(g.address).address == ip.address) {
          meter.inbound(g.data);
          sess.input(g.data);
        }
      }
    });
    final ok = await ready.future.timeout(within, onTimeout: () => false);
    if (!ok) {
      report?.call('WebRTC door: $door not reached');
      sess.close();
      s.close();
      return false;
    }
    if (!sess.send(doorProofBuild(door.key, domain: kWebrtcDoorProofDomain))) {
      sess.close();
      s.close();
      return false;
    }
    toRoute = route.attach(sess, ip, port, onEnd: () {
      s.close();
      meter.end(report);
      onEnd?.call();
    });
    if (toRoute == null) {
      sess.close();
      s.close();
      return false;
    }
    report?.call('WebRTC door: tunnel to $door stands');
    return true;
  } on Object catch (e) {
    report?.call('WebRTC door: $door not reached ($e)');
    session?.close();
    socket?.close();
    return false;
  }
}
