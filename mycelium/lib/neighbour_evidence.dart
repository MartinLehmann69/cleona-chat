/// What a fixed neighbour said about its own reachability in its `0x25`
/// (V4.2 §5.2, §8.1, §11.8a; D-113, S417).
///
/// A contact's device holds a contact's place only while its reachability is
/// evidenced — an address class is not evidence (§11.8a). Only the device
/// itself has the evidence (its open check, a granted mapping, its board's
/// proof); it says it in the evidence byte of every `0x25` that answers a
/// `0x24` with bit 0x40 (`code_registration.dart`). This file keeps the last
/// statement per neighbour:
///
///  * `true`  — evidenced: the device qualifies (§5.2);
///  * `false` — not evidenced: it gives up its place at that edge and takes
///    none until an edge of its own (it leaves the list and comes back as a
///    new neighbour) or the own network change;
///  * `null`  — nothing said since the last start or network change, or a
///    device of an earlier 4.2 version whose `0x25` carries no byte: the
///    address rule decides as before (§5.2).
///
/// Beside it, whether the byte showed the keeper capability (§16.2.5
/// "Keepers", R-1 a): the owner's keeper list takes such a fixed neighbour
/// as its third stage ([keeperShown]). A neighbour of 4.2.8 or 4.2.9 never
/// shows it and is not taken.
///
/// No packet of its own, no clock, no repeat (rule 5): the statement rides
/// the `0x25` the registration edges of §8.1 bring anyway. In memory only,
/// like the record keys (`neighbour_keys.dart`). Keyed by [Neighbour.id] —
/// local, per run, kept across a merge — and by the network change count
/// (`Readiness.resets`): a statement from before the last network change
/// says nothing about the new network.
library;

import 'package:mycelium/neighbour.dart' show Neighbour;
import 'package:mycelium/node.dart';

final Expando<Map<int, ({bool evidenced, bool keeper, int resets})>> _said =
    Expando('reachability evidence of fixed neighbours');

final Expando<void Function()> _keeperListener =
    Expando('a fixed neighbour showed the keeper capability');

final Expando<List<void Function()>> _reachableListeners =
    Expando('a fixed neighbour showed evidenced reachability');

extension NeighbourEvidence on Node {
  /// The `0x25` of the neighbour [id] said [evidenced] (`null`: no byte) and
  /// [keeper]. `true` if that changed what [evidenceOf] answers. Statements
  /// of neighbours no longer in the list are dropped here — leaving the list
  /// is an edge of that neighbour, and its next arrival is a new one. A
  /// keeper capability shown anew calls [onKeeperShown].
  bool evidenceHeard(int id, bool? evidenced, {bool keeper = false}) {
    final before = evidenceOf(id);
    final keeperBefore = keeperShown(id);
    final m = _said[this] ??= {};
    final ids = {for (final n in neighbourhood.all) n.id, id};
    m.removeWhere((k, _) => !ids.contains(k));
    if (evidenced == null) {
      m.remove(id);
    } else {
      m[id] = (
        evidenced: evidenced,
        keeper: evidenced && keeper,
        resets: readiness.resets
      );
    }
    if (!keeperBefore && keeperShown(id)) _keeperListener[this]?.call();
    if (evidenced == true &&
        before != true &&
        neighbourhood.fixedNeighbours.any((n) => n.id == id)) {
      for (final f in List.of(_reachableListeners[this] ?? const [])) {
        f();
      }
    }
    return before != evidenced;
  }

  /// [f] is called each time a FIXED neighbour's `0x25` says "evidenced"
  /// where it said otherwise or nothing before (§8.1, D-113) — an edge, no
  /// clock. There a recovery bundle whose last deposit had no holder with
  /// evidenced reachability is laid once more (§13.3.4, D-167,
  /// `recovery_bundle_reach.dart`).
  void onReachableShown(void Function() f) =>
      (_reachableListeners[this] ??= []).add(f);

  /// What the last `0x25` of the neighbour [id] said since the last start or
  /// network change; `null`: nothing (address rule, §5.2).
  bool? evidenceOf(int id) {
    final s = _said[this]?[id];
    return s == null || s.resets != readiness.resets ? null : s.evidenced;
  }

  /// Whether the last `0x25` of the neighbour [id] since the last start or
  /// network change showed the keeper capability (§16.2.5, R-1 a).
  bool keeperShown(int id) {
    final s = _said[this]?[id];
    return s != null && s.resets == readiness.resets && s.keeper;
  }

  /// Called when a fixed neighbour shows the keeper capability it had not
  /// shown before — the application's owners top up their keeper lists
  /// there (an edge, no clock). `null` removes it.
  set onKeeperShown(void Function()? f) => _keeperListener[this] = f;

  /// [evidenceOf] for the log: "yes", "no" or "unknown".
  String evidenceWord(Neighbour n) => switch (evidenceOf(n.id)) {
        true => 'yes',
        false => 'no',
        null => 'unknown',
      };
}
