/// The door as a route under the shell — packets of a tunnel go up as if they
/// had come over UDP, and packets to a tunnelled counterpart go into its
/// tunnel (S457 E-17 A; draft `berichte/S457-VORLAGE-443-VOLL.md` part A §3:
/// "dieselben 1200-B-Pakete wie auf UDP, ein Paket je Rahmen … Die Tür ist
/// ein Nachbar über einen anderen Transport, ohne Vorrechte").
///
/// ── WHERE IT STANDS ───────────────────────────────────────────────────────
///
/// ```
/// wire (UDP) → passive proof (§11.8a) → DoorRoute → shell → cover switch → splitter
/// ```
/// ABOVE the passive proof: a packet through a tunnel is no evidence that the
/// data port is reachable over UDP, and must not count as such
/// (`board_proof.dart`). Below the shell: the shell handshake, the cover
/// stream, §8.1 and §8.2 run through the tunnel unchanged — one packet per
/// WebSocket message, nothing added, nothing taken.
///
/// ── THE TWO SIDES ─────────────────────────────────────────────────────────
///
/// A caller names a tunnel by the door's address and [kDoorPort]; the door
/// names it by the address and TCP port the caller's connection came from
/// (the proxy's, behind a proxy). Both are an ordinary (address, port) to
/// everything above.
///
/// No UDP packet ever goes to [kDoorPort]: data ports are drawn from
/// 20000–60000 (§11.1), so a send there without a tunnel is a door whose
/// tunnel is gone, and it is dropped. A door drops, for the same reason,
/// what goes to a caller whose tunnel has ended ([_ended]).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/door_entry.dart' show kDoorPort;
import 'package:mycelium/packet_route.dart';
import 'package:mycelium/shell_start.dart' show kShellSize;
import 'package:mycelium/webrtc_door_route.dart' show WebrtcDoorRoute;
import 'package:mycelium/wire_target.dart' show asAddressKind;

// The route below this one in `socketBuild` (`node_helpers.dart`).
export 'package:mycelium/webrtc_door_route.dart' show WebrtcDoorRoute;

/// At most this many tunnels at once on either side — as many as a node
/// keeps neighbours (§11.8).
const int kDoorTunnelsAtMost = 32;

/// Ended tunnels remembered on the door side, so their counterparts get no
/// stray UDP.
const int _endedAtMost = 256;

class DoorRoute implements PacketRoute {
  final PacketRoute _bottom;
  final Map<String, ({WebSocket ws, Socket? raw})> _tunnels = {};
  /// Door side: tunnels whose proof has not come yet.
  final Map<String, ({WebSocket ws, Socket? raw})> _waiting = {};
  final Set<String> _ended = {};
  /// Door side: the callers whose tunnels this node admitted with the door proof (S466 T-76P3-2).
  final Set<String> _callers = {};
  void Function(Uint8List packet, InternetAddress from, int fromPort)? _up;
  final void Function(String)? report;

  /// Packets sent into and received from tunnels — §25.5-style counters.
  int sent = 0, received = 0;

  DoorRoute(this._bottom, {this.report});

  /// Whether [a]:[port] is a caller that came in through THIS node's door — a
  /// tunnel it admitted, here or at the WebRTC door below; never a door it
  /// knocked at (S466 T-76P3-2, `node_deposit.dart` `onlyThroughOwnDoor`).
  bool caller(InternetAddress a, int port) {
    final b = _bottom;
    return _callers.contains(_key(a, port)) ||
        (b is WebrtcDoorRoute && b.caller(a, port));
  }

  /// The route below — the WebRTC door's (`webrtc_door_route.dart`).
  PacketRoute get below => _bottom;

  static String _key(InternetAddress a, int port) =>
      '${asAddressKind(a).address}:$port';

  /// How many tunnels stand.
  int get count => _tunnels.length;

  /// Whether a tunnel to [a]:[port] stands.
  bool has(InternetAddress a, int port) => _tunnels.containsKey(_key(a, port));

  @override
  bool send(Uint8List packet, InternetAddress target, int targetPort) {
    final k = _key(target, targetPort);
    final t = _tunnels[k];
    if (t != null) {
      try {
        t.ws.add(packet);
        sent++;
        return true;
      } on Object {
        _end(k);
        return false;
      }
    }
    if (targetPort == kDoorPort || _ended.contains(k)) return false;
    return _bottom.send(packet, target, targetPort);
  }

  @override
  void listen(
      void Function(Uint8List packet, InternetAddress from, int fromPort) onPacket) {
    _up = onPacket;
    _bottom.listen(onPacket);
  }

  /// Takes [ws] as the tunnel to [a]:[port]: every binary message up to the
  /// shell size goes up as a packet from there. Anything else — text, an
  /// oversized message — ends the tunnel. [raw], on the door side, is closed
  /// without a byte when the tunnel ends. `false` when the tunnels are full
  /// or one to [a]:[port] stands already ([ws] is then closed by the caller).
  ///
  /// [gate] (the door side): the FIRST message is the door proof, not a
  /// packet — handed to [gate], and the tunnel ends without a byte unless it
  /// says yes within [gateWithin]. Until then nothing goes up and nothing is
  /// sent into it.
  bool attach(WebSocket ws, InternetAddress a, int port,
      {Socket? raw,
      void Function()? onEnd,
      bool Function(List<int> first)? gate,
      Duration gateWithin = const Duration(seconds: 5)}) {
    final from = asAddressKind(a);
    final k = _key(from, port);
    if (_tunnels.containsKey(k) ||
        _waiting.containsKey(k) ||
        _tunnels.length + _waiting.length >= kDoorTunnelsAtMost) {
      return false;
    }
    final t = (ws: ws, raw: raw);
    if (gate == null) {
      _tunnels[k] = t;
    } else {
      _waiting[k] = t;
      Timer(gateWithin, () {
        if (_waiting.containsKey(k)) _end(k);
      });
    }
    _ended.remove(k);
    ws.listen((m) {
      if (m is! List<int> || m.isEmpty || m.length > kShellSize) {
        _end(k);
        return;
      }
      if (_waiting.containsKey(k)) {
        if (gate != null && gate(m)) {
          _tunnels[k] = _waiting.remove(k)!;
          _callers.add(k); // the door side admitted a caller
        } else {
          _end(k);
        }
        return;
      }
      received++;
      _up?.call(m is Uint8List ? m : Uint8List.fromList(m), from, port);
    }, onDone: () {
      _end(k);
      onEnd?.call();
    }, onError: (Object e) {
      report?.call('Door: tunnel $k ended ($e)');
      _end(k);
      onEnd?.call();
    }, cancelOnError: true);
    return true;
  }

  void _end(String k) {
    _callers.remove(k);
    final t = _tunnels.remove(k) ?? _waiting.remove(k);
    if (t == null) return;
    if (_ended.length >= _endedAtMost) _ended.remove(_ended.first);
    _ended.add(k);
    final raw = t.raw;
    if (raw != null) {
      raw.destroy();
    } else {
      unawaited(t.ws.close().then((_) {}, onError: (_) {}));
    }
  }

  /// Door side: ends every tunnel this node admitted (or is still proving)
  /// as a door — when it stops being one (§11.6a "only with its user's
  /// consent"; S466 T-7609-1). Tunnels it knocked at itself carry no [raw]
  /// and stay.
  void closeAdmitted() {
    for (final e in [..._tunnels.entries, ..._waiting.entries]) {
      if (e.value.raw != null) _end(e.key);
    }
  }

  /// Ends every tunnel — on stop.
  void closeAll() {
    for (final k in [..._tunnels.keys, ..._waiting.keys]) {
      _end(k);
    }
  }
}

/// The route of the node whose cover stream is [key] — set where the sockets
/// are built (`node_helpers.dart` `socketBuild`), read by the host's door
/// (`host_door.dart`).
final Expando<DoorRoute> doorRoutes = Expando('door route');
