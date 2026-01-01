/// Learning the own public address (V4.2 §7.3, §17.3) — whom a node asks,
/// and at which edges.
///
/// §7.3: "A node asks a neighbour that is reachable from outside. The
/// neighbour answers with the address and port it saw the request arrive
/// from" (`0x40`/`0x41`). §17.3: "the node's own public address is the one a
/// neighbour reports from what it saw" — the observed call candidate.
///
/// ── WHY ITS OWN FILE (S459 L2-19) ──────────────────────────────────────────
///
/// Until S459 the question was asked only at the end of reading the relays
/// (`host_outside.dart`, source 4), of the addresses read there. Since S457
/// E-17 B-F2 a (D-170) the relays are read only when no neighbour answers —
/// so a node with answering neighbours never learned its public address
/// after a restart, and every call named private candidates only (lab run 2
/// S459: the emulator logged `own public address` after its first start and
/// never again; `Layer D does not carry … punch window was cancelled`).
/// D-170 restricted the reading of the relays, not the learning of §7.3.
///
/// ── WHEN, AND WHAT IT COSTS ────────────────────────────────────────────────
///
/// At the edges of a round (`OutsideSource.afterSources`: start, network
/// change, a removal that refills, the user switching source 4 on) and only
/// while the address of this edge is missing ([publicAddressAsk] `before`):
/// at most [kOutsideAskAtMost] questions of 16 B, each answered by one `0x41`,
/// stopping at the first answer. No clock, no repeat outside the edges, no
/// new packet (rule 5).
library;

import 'dart:io';

import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/neighbour.dart' show Neighbour;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_outside.dart';
import 'package:mycelium/outside_address.dart' show fromOutsideReachable;

/// At most how many found addresses are asked for the own public
/// address — as many as a deposit addresses neighbours
/// (§8.2 "three"). Every question is a round trip.
const int kOutsideAskAtMost = 3;

/// The address question of §7.3 — [NodeOutside.publicAddressLearn]; a probe
/// stages it, because a neighbour reachable from outside does not exist on
/// the loopback.
typedef PublicAsk = Future<CardAddress?> Function(InternetAddress ip, int port);

/// The neighbours to ask: per neighbour its first address that answered in
/// this run (§22.7.1), is IPv4 and is reachable from outside (§7.3).
List<(InternetAddress, int)> answeringOutside(Iterable<Neighbour> all) => [
      for (final n in all)
        if (n.addresses
                .where((a) =>
                    a.answering &&
                    a.address.type == InternetAddressType.IPv4 &&
                    fromOutsideReachable(a.address))
                .firstOrNull
            case final a?)
          (a.address, a.port)
    ];

/// Asks up to [kOutsideAskAtMost] of [targets] for the own public address
/// until one answers — only while the address of this edge is missing:
/// [before] is the one held when the edge began (it no longer counts as
/// current), a newer one ends the question unasked. [ask] defaults to
/// [NodeOutside.publicAddressLearn]. Returns the number asked.
Future<int> publicAddressAsk(Node k, Iterable<(InternetAddress, int)> targets,
    {required CardAddress? before, PublicAsk? ask}) async {
  final o = k.publicAddress;
  if (o != null && !identical(o, before)) return 0;
  final learn = ask ?? k.publicAddressLearn;
  var asked = 0;
  for (final (ip, port) in targets) {
    // IPv4 only, as the relay round always did: the observed address is what
    // an IPv4 translator hides; a global IPv6 stands on the own interface
    // (§11.1) and is named from there.
    if (ip.type != InternetAddressType.IPv4) continue;
    if (!fromOutsideReachable(ip)) continue;
    if (asked >= kOutsideAskAtMost) break;
    asked++;
    if (await learn(ip, port) != null) break;
  }
  return asked;
}
