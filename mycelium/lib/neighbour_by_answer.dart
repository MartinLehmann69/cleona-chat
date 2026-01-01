/// Neighbours that came into the list by their OWN answer — no hint named
/// them before: a deposit receipt, the answer to "who are you", a return
/// (V4.2 §8.2, §11.8.3, §11.8.6).
///
/// §8.2: "When a new neighbour is found (§11.8), that neighbour alone is
/// asked." A RETURN is no find (§11.8.6: the answer "makes the neighbour
/// answering again"). Without that line a holder that leaves one question
/// unanswered and answers every other would loop: asked, silent, removed,
/// back by its own answer, asked again — traffic without end (§5.4, D-9).
/// So an address has this edge at most once between two network changes; what
/// a hint or the segment call found counts as well ([mark]).
///
/// No clock and no packet of its own; memory only, bounded (§20.2).
library;

import 'dart:async';
import 'dart:io';

import 'package:mycelium/node.dart';

class FoundByAnswer {
  /// At most this many addresses are remembered, the oldest gives way — the
  /// bound of `DroppedAddresses`. One that gave way can have one more edge.
  static const int atMost = 1024;

  final Node _k;

  /// The host's edge "new neighbour", for all finds of one turn together.
  final void Function(List<(InternetAddress, int)> fresh) _edge;

  /// `address:port` that had the edge since [_section] began, oldest first.
  final Set<String> _had = {};

  /// The finds of this turn, and whether their microtask is on its way.
  final List<(InternetAddress, int)> _turn = [];
  bool _underWay = false;

  /// The network change ([Readiness.resets]) all of the above belongs to.
  int _section = -1;

  FoundByAnswer(this._k, this._edge) {
    _k.neighbourhood.onNewByAnswer = _found;
  }

  /// [a]:[p] has the edge "new neighbour" now; `false` if it had it before in
  /// this section. One seen again counts as the newest.
  bool mark(InternetAddress a, int p) {
    _sectionCheck();
    final key = '${a.address}:$p';
    final before = _had.remove(key);
    _had.add(key);
    if (_had.length > atMost) _had.remove(_had.first);
    return !before;
  }

  /// `Neighbourhood.confirm` took [a]:[p] in. The edge follows in a microtask:
  /// `confirm` also runs inside a join or a move, and finds of one turn are ONE.
  void _found(InternetAddress a, int p) {
    if (!mark(a, p)) return; // a return, not a find
    _turn.add((a, p));
    if (_underWay) return;
    _underWay = true;
    scheduleMicrotask(_fire);
  }

  void _fire() {
    _underWay = false;
    _sectionCheck();
    // What gave way to the cap within the turn is no neighbour: asked, its
    // answer would take it in again and displace another one.
    final fresh = [
      for (final (a, p) in _turn)
        if (_k.neighbourhood.holding(a, p) != null) (a, p)
    ];
    _turn.clear();
    if (fresh.isEmpty) return;
    try {
      _edge(fresh);
    } on Object catch (e) {
      _k.report('Edge "new neighbour" (own answer) failed: $e');
    }
  }

  /// After a network change every address can be found anew, and a find from
  /// before it is dropped: that change is an edge of §8.2 itself.
  void _sectionCheck() {
    if (_section == _k.readiness.resets) return;
    _section = _k.readiness.resets;
    _had.clear();
    _turn.clear();
  }
}
