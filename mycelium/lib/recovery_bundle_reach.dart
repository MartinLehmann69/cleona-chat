/// The recovery bundle and the reachability of its holders (V4.2 §13.3.4
/// "When a reachable holder appears"; D-167, owner S453 E-8/E-9; finding
/// NT-00Z4-1 in `berichte/S453-RCA-NACHTEST-00Z4.md`).
///
/// A device whose last deposit of a bundle had no holder with evidenced
/// reachability (§11.8a) lays that bundle once more, outside the 3-day
/// cadence, as soon as one of its fixed neighbours shows evidenced
/// reachability (§8.1) — once until its next deposit. A device elsewhere
/// reaches a holder only through its public address; a bundle that lies
/// only with holders reachable inside one segment is not found from outside.
///
/// ── WHICH HOLDERS ──────────────────────────────────────────────────────
///
/// The ones the deposit addresses: the first [kDepositHolders] candidates
/// of `holdersNamedFirst` (§8.2) — the same list `depositNamed` takes. One
/// that stands in for a failed holder is not seen here.
///
/// ── EVIDENCED ──────────────────────────────────────────────────────────
///
/// What the neighbour's own `0x25` said (D-113, `neighbour_evidence.dart`);
/// where it said nothing (not yet, or a device of 4.2.8/4.2.9 whose `0x25`
/// carries no byte) the address rule of §5.2 (`reachableNeighbour`). A
/// holder that is no neighbour (a former fixed neighbour named after a
/// takeover) has no evidence here.
///
/// ── WHEN ───────────────────────────────────────────────────────────────
///
/// An event, no clock (§5.4, rule 5): the `0x25` the registration edges of
/// §8.1 bring anyway (`NeighbourEvidence.onReachableShown`). A fixed
/// neighbour that became evidenced while the deposit ran is caught when it
/// ends ([dueAfterDeposit]); one that was evidenced already at its start
/// lays nothing at its end — else every such deposit would call the next.
library;

import 'dart:io';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/neighbour_evidence.dart';
import 'package:mycelium/neighbourhood_seat.dart' show reachableNeighbour;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_first_contact_box.dart';
import 'package:mycelium/post_box_holders.dart' show kDepositHolders;

/// The holders a bundle deposit names first (§13.3.1, §13.3.4): [first] —
/// the former fixed neighbours for 7 days after a takeover — then the own
/// fixed neighbours that are not among them.
List<CardAddress> bundleNamed(Node node, List<CardAddress> first) {
  final named = <CardAddress>[...first];
  for (final f in node.neighbourhood.fixedNeighbours) {
    final c = f.asCardAddress;
    if (!named.any((n) => n.port == c.port && _sameIp(n.address, c.address))) {
      named.add(c);
    }
  }
  return named;
}

/// Whether the last deposit of ONE bundle had a holder with evidenced
/// reachability — see the library comment.
class BundleReach {
  final Node node;

  BundleReach(this.node);

  /// The last placed deposit had no holder with evidenced reachability, and
  /// the bundle was not laid once more for it yet.
  bool lacking = false;

  bool _startReachable = false;
  Set<int> _startShown = const {};
  Set<int> _lastShown = const {};
  bool _open = false;
  bool _placedReachable = false;

  /// The last placed deposit had a holder with evidenced reachability and no
  /// deposit started since (§13.3.4, D-167): what a device outside the
  /// segment can find. False while a deposit runs — also the renewal for
  /// D-167 — and after one that ended NOT placed, until the next placed one.
  /// Read only (state for the UI and the tests); it decides nothing.
  bool get placedReachable => _placedReachable && !_open;

  /// [f] is called at every edge "a fixed neighbour shows evidenced
  /// reachability" of [node] (`NeighbourEvidence.onReachableShown`).
  void listen(void Function() f) => node.onReachableShown(f);

  /// A deposit naming [named] first starts now.
  void starts(List<CardAddress> named) {
    _open = true;
    _startShown = _shown();
    _startReachable = node
        .holdersNamedFirst(named)
        .take(kDepositHolders)
        .any((h) => _evidenced(h.$1, h.$2));
  }

  /// The deposit of the last [starts] was placed (§8.2). Returns [lacking].
  bool placed() {
    _open = false;
    _placedReachable = _startReachable;
    lacking = !_startReachable;
    _lastShown = _startShown;
    return lacking;
  }

  /// After a deposit ended: [lacking], and a fixed neighbour shows evidenced
  /// reachability that did not at the start of the last placed deposit.
  bool get dueAfterDeposit =>
      lacking && _shown().any((id) => !_lastShown.contains(id));

  Set<int> _shown() => {
        for (final f in node.neighbourhood.fixedNeighbours)
          if (node.evidenceOf(f.id) == true) f.id,
      };

  bool _evidenced(InternetAddress address, int port) {
    final n = node.neighbourhood.holding(address, port);
    if (n == null) return false;
    return switch (node.evidenceOf(n.id)) {
      true => true,
      false => false,
      null => reachableNeighbour(
          n, (a) => node.neighbourhood.openNetwork(a.address)),
    };
  }
}

bool _sameIp(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
