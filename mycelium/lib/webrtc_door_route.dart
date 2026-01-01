/// The WebRTC door as a route under the shell — the same place and the same
/// rule as the door on 443 (`door_route.dart`): packets of a data channel go
/// up as if they had come over UDP, packets to a tunnelled counterpart go
/// into its data channel, one 1,200-B packet per message (D-176 (2); build
/// plan `berichte/S461-BAUPLAN-WEBRTC-TUER-TARNUNG.md` 1.5).
///
/// ── WHERE IT STANDS ───────────────────────────────────────────────────────
///
/// ```
/// wire (UDP) → passive proof (§11.8a) → WebrtcDoorRoute → DoorRoute → shell → …
/// ```
/// Above the passive proof (a packet through a tunnel is no evidence that
/// the data port is reachable), below the door on 443 — the two never see
/// each other's tunnels.
///
/// ── NAMES ─────────────────────────────────────────────────────────────────
///
/// A caller names its tunnel by the door's address and the door's own UDP
/// port, the door by the caller's address and source port. The door's port
/// is never a data port of the door; a datagram to it outside a tunnel
/// would land in front of the door's gate and be dropped there. So a send
/// to a door endpoint this node knocked at ([doorEndpoint]) or to a tunnel
/// that ended is dropped here — it never leaves on UDP.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/door_route.dart' show DoorRoute, kDoorTunnelsAtMost;
import 'package:mycelium/packet_route.dart';
import 'package:mycelium/shell_start.dart' show kShellSize;
import 'package:mycelium/webrtc_door_session.dart';
import 'package:mycelium/wire_target.dart' show asAddressKind;

/// Ended tunnels and knocked door endpoints remembered, so their
/// counterparts get no stray UDP.
const int _rememberedAtMost = 256;

class WebrtcDoorRoute implements PacketRoute {
  final PacketRoute _bottom;
  final Map<String, WebrtcDoorSession> _tunnels = {};
  final Map<String, WebrtcDoorSession> _waiting = {};
  final Set<String> _ended = {};
  final Set<String> _doors = {};
  /// Door side: the callers whose tunnels this node admitted with the door proof (S466 T-76P3-2).
  final Set<String> _callers = {};
  final Map<String, void Function()> _onEnd = {};
  void Function(Uint8List packet, InternetAddress from, int fromPort)? _up;
  final void Function(String)? report;

  /// Packets sent into and received from data channels.
  int sent = 0, received = 0;

  WebrtcDoorRoute(this._bottom, {this.report});

  static String keyOf(InternetAddress a, int port) =>
      '${asAddressKind(a).address}:$port';

  /// How many tunnels stand (admitted ones only).
  int get count => _tunnels.length;

  /// How many are open or waiting for their proof.
  int get held => _tunnels.length + _waiting.length;

  /// Whether a tunnel to [a]:[port] stands.
  bool has(InternetAddress a, int port) => _tunnels.containsKey(keyOf(a, port));

  /// Whether [a]:[port] is a caller admitted at THIS node's WebRTC door — never a door it knocked at.
  bool caller(InternetAddress a, int port) => _callers.contains(keyOf(a, port));

  /// [a]:[port] is a WebRTC door this node knocks at: no UDP goes there
  /// outside a tunnel.
  void doorEndpoint(InternetAddress a, int port) {
    if (_doors.length >= _rememberedAtMost) _doors.remove(_doors.first);
    _doors.add(keyOf(a, port));
  }

  @override
  bool send(Uint8List packet, InternetAddress target, int targetPort) {
    final k = keyOf(target, targetPort);
    final t = _tunnels[k];
    if (t != null) {
      if (t.send(packet)) {
        sent++;
        return true;
      }
      end(k);
      return false;
    }
    if (_doors.contains(k) || _ended.contains(k) || _waiting.containsKey(k)) {
      return false;
    }
    return _bottom.send(packet, target, targetPort);
  }

  @override
  void listen(
      void Function(Uint8List packet, InternetAddress from, int fromPort) onPacket) {
    _up = onPacket;
    _bottom.listen(onPacket);
  }

  /// Takes [s] as the tunnel to [a]:[port]. Returns the function its data
  /// channel messages go to, or `null` when the tunnels are full or one to
  /// [a]:[port] stands ([s] is then closed by the caller).
  ///
  /// [gate] (the door side): the FIRST message is the door proof, handed to
  /// [gate]; the tunnel ends unless it says yes within [gateWithin].
  ///
  /// [onEnd] runs once when the tunnel ends, whoever ended it.
  void Function(Uint8List message)? attach(
      WebrtcDoorSession s, InternetAddress a, int port,
      {bool Function(List<int> first)? gate,
      void Function()? onEnd,
      Duration gateWithin = const Duration(seconds: 5)}) {
    final from = asAddressKind(a);
    final k = keyOf(from, port);
    if (_tunnels.containsKey(k) ||
        _waiting.containsKey(k) ||
        held >= kDoorTunnelsAtMost) {
      return null;
    }
    if (onEnd != null) _onEnd[k] = onEnd;
    if (gate == null) {
      _tunnels[k] = s;
    } else {
      _waiting[k] = s;
      Timer(gateWithin, () {
        if (_waiting.containsKey(k)) end(k);
      });
    }
    _ended.remove(k);
    return (m) {
      if (m.isEmpty || m.length > kShellSize) {
        end(k);
        return;
      }
      if (_waiting.containsKey(k)) {
        if (gate != null && gate(m)) {
          _tunnels[k] = _waiting.remove(k)!;
          _callers.add(k); // the door side admitted a caller
        } else {
          end(k);
        }
        return;
      }
      if (!_tunnels.containsKey(k)) return;
      received++;
      _up?.call(m, from, port);
    };
  }

  /// Ends the tunnel [k] (`ip:port`) — its session is closed.
  void end(String k) {
    _callers.remove(k);
    final s = _tunnels.remove(k) ?? _waiting.remove(k);
    if (s == null) return;
    if (_ended.length >= _rememberedAtMost) _ended.remove(_ended.first);
    _ended.add(k);
    try {
      s.close();
    } on Object catch (e) {
      report?.call('WebRTC door: closing $k failed ($e)');
    }
    _onEnd.remove(k)?.call();
  }

  /// Ends every tunnel — on stop.
  void closeAll() {
    for (final k in [..._tunnels.keys, ..._waiting.keys]) {
      end(k);
    }
  }
}

/// The WebRTC route under [door] — built where the sockets are built
/// (`node_helpers.dart` `socketBuild`: `DoorRoute(WebrtcDoorRoute(proof))`).
WebrtcDoorRoute? webrtcDoorRouteUnder(DoorRoute? door) {
  final b = door?.below;
  return b is WebrtcDoorRoute ? b : null;
}
