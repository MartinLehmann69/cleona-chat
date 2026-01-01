/// Is a neighbour that was given a place in the open set still there
/// (V4.2 §11.8.8, D-208)?
///
/// Cover expects no answer, and under a standing link it never fails: a
/// neighbour that vanished stayed "answering" and was drawn like a live one
/// — 496 of 587 cover packets of seven nodes went to nodes long gone
/// (`berichte/S471-RCA-21B02-NACHTEST3.md` N3-1). So before the FIRST cover
/// packet to a neighbour that was given a place, and only when nothing has
/// arrived from it for [kLinkSilence], it gets the address question `0x40`
/// once. Unanswered, the transport declares the address failed or not
/// (§11.3a); a removal draws the place anew (`Neighbourhood.useFailed`).
/// Quiet alone removes nobody (§11.8.5): the evidence is the unanswered
/// request.
///
/// The question goes out AT a drawn moment, in place of that cover packet,
/// and has its size — no clock, no send time of its own. Until it is decided
/// the draws go to the other places. Where silence proves nothing (a dead
/// uplink, §11.3a) the neighbour keeps its place and gets cover as before:
/// that is what finds the way back.
///
/// Whether a place is newly given is read at the drawn moments: a neighbour
/// that lost and regained its place between two of them counts as staying.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:mycelium/neighbourhood.dart' show Neighbour;
import 'package:mycelium/node.dart';

class OpenSetAsk {
  final Node _k;
  final void Function(String)? _report;

  /// Neighbours (by id) whose present place needs no question any more.
  final Set<int> _settled = {};

  /// Neighbours whose question is out.
  final Set<int> _asking = {};

  OpenSetAsk(this._k, this._report);

  /// The target of this drawn moment out of [set], or `null` when the moment
  /// went to a question or every place waits for the answer to one.
  (InternetAddress, int)? choose(List<(InternetAddress, int)> set, Random random) {
    final free = <((InternetAddress, int), Neighbour?)>[];
    final ids = <int>{};
    for (final t in set) {
      final n = _k.neighbourhood.holding(t.$1, t.$2);
      if (n != null) ids.add(n.id);
      if (n == null || !_asking.contains(n.id)) free.add((t, n));
    }
    _settled.retainAll(ids);
    if (free.isEmpty) return null;
    final (target, n) = free[random.nextInt(free.length)];
    if (n == null || !_settled.add(n.id) || _heardLately(n)) return target;
    unawaited(_ask(n.id, target.$1, target.$2));
    return null;
  }

  /// Whether anything arrived from [n] within the link silence: a packet
  /// under its link, or an answer that stamped it (the neighbour call has no
  /// link).
  bool _heardLately(Neighbour n) =>
      _k.readiness.answeredRecently(n) ||
      n.addresses.any((a) => _k.stands(a.address, a.port));

  Future<void> _ask(int id, InternetAddress a, int p) async {
    _asking.add(id);
    _report?.call('Open set: ${a.address}:$p quiet — asked before its first '
        'cover packet (§11.8.8)');
    try {
      final answered = await _k.outsideRoute.whatIsMyAddress(a, p) != null;
      final removed = _k.neighbourhood.holding(a, p) == null;
      // Its other addresses are asked the same way (§11.3a).
      if (removed) _settled.remove(id);
      _report?.call('Open set: ${a.address}:$p '
          '${answered ? 'answered' : 'did not answer'}'
          '${removed ? ' — removed' : ', keeps its place'}');
    } finally {
      _asking.remove(id);
    }
  }
}
