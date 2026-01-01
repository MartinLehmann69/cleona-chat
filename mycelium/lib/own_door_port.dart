/// The port of this node's quiet door while it listens (§11.6a; S457
/// door lab run 8).
///
/// A caller behind a proxy has the door as its one fixed neighbour, named
/// under the door's address and port 443. The node that IS the door must
/// recognise that name as itself (`ownTarget`, `node_helpers.dart`) — else
/// it hands the packets meant for its own caller (§8.1, D-110: a code
/// registered here goes directly to its device) out on UDP to its own 443,
/// where only TCP listens, and the caller never gets them (measured: Doris
/// sent `0x22 … to <own address>:443`, Jakob's acceptance never arrived).
///
/// Kept beside the node, not in it: `node.dart` is at its line budget.
/// Set by `HostDoor` when its listener opens, cleared when it closes.
library;

import 'dart:typed_data';

import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/node.dart' show Node;

final Expando<int> _doorPorts = Expando('own door port');
final Expando<int> _webrtcDoorPorts = Expando('own WebRTC door port');

/// Sets or clears (null) the port [k]'s door listens under.
void ownDoorPortSet(Node k, int? port) => _doorPorts[k] = port;

/// Sets or clears (null) the UDP port [k]'s WebRTC door listens under
/// (S461, `host_door_webrtc.dart`) — a caller through it names the door so.
void ownWebrtcDoorPortSet(Node k, int? port) => _webrtcDoorPorts[k] = port;

/// The port [k]'s door listens under, or null when it is no door.
int? ownDoorPort(Node k) => _doorPorts[k];

/// Whether [to] names [k]'s own door under its confirmed public address — the
/// address the door's entries carry behind a translator (§7.3), with 443 or
/// the WebRTC door's own UDP port.
bool ownPublicDoor(Node k, CardAddress to) {
  final pub = k.publicAddress;
  if (pub == null) return false;
  if (to.port != ownDoorPort(k) && to.port != _webrtcDoorPorts[k]) {
    return false;
  }
  return _same(pub.address, to.address);
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
