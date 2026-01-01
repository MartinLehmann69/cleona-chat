/// "Losing the way" for a sender the recipient names but that does not hold
/// the recipient's code (V4.2 §8.1; S466 L-A-1,
/// `berichte/S466-RCA-LAUF-ANDROID.md`, built in `berichte/S466-BAU-ANDROID.md`).
///
/// §8.1 forwarder step 3: a node that does not hold a code "answer[s] `0x21`
/// with the code, so that the sender learns this way is closed instead of
/// waiting". §8.1 "Losing the way": "A sender that receives `0x21` and has no
/// acknowledgement from step 4 within its window sends one `0x23`".
///
/// A sender that is itself a fixed neighbour the recipient named is that
/// forwarder for its own sending. When it does not hold the recipient's code
/// — measured in the lab: the app was ended and opened again, its code table
/// lives only in memory, and the recipient had meanwhile taken another fixed
/// neighbour without telling anybody ("A change costs no packet of its own")
/// — step 3 leaves out the own address (`code_send.dart` [heldHereFirst],
/// S453 NA-1) and, with no other named neighbour, sends nothing at all. No
/// node then answers `0x21`, and the `0x23` never started: every sending to
/// that contact stayed with the holders for 41 minutes, until the contact
/// itself wrote and carried its new list (E2E run 15.12.2026, AVM 11.08,
/// 19.06, 19.A01, 27.A01, VM 13, 30.A01).
///
/// The sender therefore counts this case as the `0x21` its own forwarder
/// step 3 gives: the same window, then ONE `0x23` under the same bound (at
/// most one per contact per hour, [CodeRoute.whereAreYou]); the answer sends
/// again what rests (D-76). No packet of its own and no clock beyond the one
/// window after a sending (working rule 5). Unlike a received `0x21`, the open
/// sending stays listed: when the recipient's `0x24` does arrive here,
/// [heldNowDue] still sends it again (S462 GJC-1, S466 T-76P3-1, D-192), and
/// its receipt ends the window without a `0x23`.
library;

import 'dart:async';

import 'package:mycelium/address.dart';
import 'package:mycelium/card_address.dart';
import 'package:mycelium/code_send_held_now.dart' show OpenSending;
import 'package:mycelium/ladder.dart' show LadderStep, Shipment;
import 'package:mycelium/node_helpers.dart' show hexFrom;

/// Whether the recipient of [s] named this node ([self]) as a fixed neighbour
/// while this node does not hold its code ([held] `false`) AND step 3 left no
/// packet — the case of the file head. No case:
///  * an acknowledged sending (§9.2);
///  * a call signal: §8.1 "A call signal does not start a `0x23`; the
///    missed-call message that follows it does" (S466 Fable A-1);
///  * a step 3 that sent a `0x22` to the other named neighbours: that way is
///    not lost — a neighbour without the code answers `0x21` itself, one with
///    it hands on (S466 Fable A-2; as [heldNowDue]). Read when the caller
///    remembers the sending (`node.dart` `_ladder.send` → `shipmentRemember`):
///    `Ladder.send` is synchronous and step 3 enters [Shipment.started] in
///    `Shipment._send` only when its action returned that a packet left
///    (`ladder.dart` `_send`, S459 L2-15b), so [Shipment.started] is final for
///    step 3 by then.
bool namedNotHeld(Shipment s,
    {required bool held, required bool Function(CardAddress a) self}) {
  if (held || s.finished || s.target.signal) return false;
  if (s.started.contains(LadderStep.neighbour)) return false;
  final t = s.target;
  final named = t.neighbours.isEmpty
      ? [if (t.neighbour case final n?) n]
      : t.neighbours;
  return named.any(self);
}

/// The window of §8.1 "Losing the way": after [window], unless one of [open]
/// is acknowledged by then (also through step 4), [search] — the ONE `0x23`
/// for the first of them. [clocks] holds the clock until it fires, so that
/// stopping the node cancels it. Shared by a received `0x21` and the case of
/// [namedNotHeld].
void routeLossWindowStart(List<OpenSending> open, Duration window,
    List<Timer> clocks, void Function(Address to, Address from) search) {
  final o = open.first;
  late final Timer clock;
  clock = Timer(window, () {
    clocks.remove(clock);
    if (open.any((e) => e.s.finished)) return;
    search(o.to, o.from);
  });
  clocks.add(clock);
}

/// Per code route: the `0x23` per contact (identifier hex) that THIS case
/// started, with the time [CodeRoute.searched] noted for it.
final Expando<Map<String, DateTime>> _started =
    Expando<Map<String, DateTime>>('S466 E-13 0x23 of namedNotHeld');

/// The search of the window of [namedNotHeld]: ONE `0x23` through [search]
/// ([CodeRoute.whereAreYou], bound one per contact per hour); when it went
/// out, it is remembered as started by this case ([route]: the code route,
/// [searched]: its [CodeRoute.searched]). A received `0x21` starts
/// [search] directly and is not remembered.
void namedNotHeldSearch(Object route, Map<String, DateTime> searched,
    bool Function(Address to, Address from) search, Address to, Address from) {
  if (!search(to, from)) return;
  final who = hexFrom(to.identifier);
  final at = searched[who];
  if (at != null) (_started[route] ??= {})[who] = at;
}

/// Whether the `0x23` to [who] noted at [asked] was started by
/// [namedNotHeld] — owner S466 E-13 ("f5 a"): only then does its answer send
/// the placed and placing sendings to that recipient once more on steps 1
/// and 3 (D-192 extended, `where_are_you_answer.dart`).
bool startedByNamedNotHeld(Object route, String who, DateTime asked) =>
    _started[route]?[who] == asked;
