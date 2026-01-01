/// The responding neighbours that can point further (V4.2 §11.9, §11.8a;
/// D-170, owner decision S462 E-3 "F1 a").
///
/// The relays (source 4) are read when, after sources 1–3, the board and the
/// slice directory, no neighbour answers that can point further
/// (`host_outside.dart` [outsideReadWanted]). A neighbour whose `0x25` says
/// its reachability is not evidenced keeps no board (§11.8a, `board.dart`:
/// without proof it answers with its own addresses and no entry) and does not
/// count. One that said nothing — no byte (4.2.8) or not yet said since the
/// last start or network change — counts as before
/// (`neighbour_evidence.dart`, `null`), unless its board answered.
///
/// Only a fixed neighbour says a `0x25`; the board answer comes from every
/// one that is asked. Where no `0x25` spoke, a last answer without an entry
/// says the same — no board to point further with — and the neighbour does
/// not count (S469 R-1A02, [Board.answeredEmpty]). Where one spoke, it
/// decides alone: a neighbour with evidenced reachability counts even while
/// its board is empty (§11.9 "never reaches this step").
///
/// Counted like [Readiness.respondingCount]: per NODE, answered in this run.
/// No packet, no clock: it is read at the edges of §11.8 only.
library;

import 'package:mycelium/board.dart' show Board;
import 'package:mycelium/board_node.dart';
import 'package:mycelium/neighbour_evidence.dart';
import 'package:mycelium/node.dart';

extension RespondingWithWay on Node {
  /// How many different nodes answered in this run and can point further: by
  /// their last `0x25`, or, where none spoke, unless their last board answer
  /// had no entry.
  int get respondingWithWayCount => neighbourhood.all
      .where((n) =>
          n.addresses.any((a) => a.answering) &&
          (evidenceOf(n.id) ?? !(board?.answeredEmpty(n) ?? false)))
      .length;
}
