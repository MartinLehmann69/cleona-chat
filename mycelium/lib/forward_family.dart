/// Where the inner packet of a `0x22` goes — the address family rule of
/// the forwarder (V4.2 §8.1 rule 1, §11.1; S394 V5).
///
/// Measured 24.09.2026 in the lab: the phone named its fixed neighbour by
/// IPv6 in the way back of a bundle request; the forwarder on the other
/// side has no IPv6 socket and knew the same node only by IPv4 —
/// `wire: not sent … no IPv6 socket (errno 97)`, the bundle was lost. The
/// rule: "hand the inner packet to the next address. If this node has no
/// socket for that address's family, it uses another address of the same
/// neighbour (§11.8); if it knows none, it hands the `0x22` on, hop count
/// minus one, to one open neighbour (§5.2) that has an address in that
/// family — at most once, the hop count bounds it."
///
/// Separate from `forward.dart`, which knows no network and no neighbours,
/// and from `node_codes.dart`, which is at its line budget.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/own_proven.dart' show ownProven;
import 'package:mycelium/forward.dart' show NextStep;
import 'package:mycelium/node.dart';
import 'package:mycelium/own_segment.dart' show namedTargetAllowed, onThisMachine;
import 'package:mycelium/wire_target.dart' show asAddressKind;

/// The next step for a `0x22` to [next] that came from [from]:[fromPort].
/// `null`: no address of the target's family and no open neighbour that
/// has one, or a loopback address another machine named ([namedTargetAllowed])
/// — the packet goes nowhere, and the caller says so.
NextStep? familyStep(
    Node k, CardAddress next, InternetAddress from, int fromPort) {
  final a = InternetAddress.fromRawAddress(next.address);
  if (!namedTargetAllowed(a, from)) {
    k.report('0x22 from ${from.address}:$fromPort names a loopback address — '
        'not handed on');
    return null;
  }
  if (k.speaks(a)) return (target: (address: a, port: next.port), detour: false);
  // Another address of the same neighbour — it named `next` as its own
  // (a name, `neighbour.dart`); its addresses are of an own address family.
  final same = k.neighbourhood.recognise(next);
  if (same != null) {
    return (target: (address: same.address, port: same.port), detour: false);
  }
  // One open neighbour that has an address in that family — never the one
  // the `0x22` came from.
  for (final o in k.neighbourhood.openSet()) {
    if (o.has(from, fromPort) || !o.inFamily(a.type)) continue;
    return (target: (address: o.address, port: o.port), detour: true);
  }
  return null;
}

/// Is [named]:[port] this node itself? An address of this machine, own port —
/// or an address the shell proved to be this node (D-92 A.4, `own_proven.dart`).
bool isSelf(Node k, InternetAddress named, int port) {
  final a = asAddressKind(named);
  return (port == k.port && onThisMachine(a)) ||
      ownProven(k, CardAddress(Uint8List.fromList(a.rawAddress), port));
}
