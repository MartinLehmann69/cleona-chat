/// "A neighbour that does not answer gives way" (v4_2 §8.2, D-213): when the
/// address of a neighbour asked at a collection edge has failed (§11.3a)
/// before it answered anything, the next node of the neighbour list not
/// asked at this moment is asked in its place — at most [kMoveUpAtMost] per
/// moment, for the identities' own post only.
///
/// "Has failed" is the transport's verdict, not a silence of the collector:
/// a node that confirms nobody the same way declares nothing failed
/// (§11.3a), and then nobody moves up. The verdict is read where it is kept
/// — a failed address has left the neighbour list and stands in the removal
/// memory (`Readiness.addressFailed`). `Readiness.flagged` is not that
/// verdict: it also names an address that was silent WITHOUT being declared.
/// Both ways a conversation can fail have it by the time the collector
/// reports the end: the shell declares a failed handshake before the send's
/// future is heard, the collector its own silent holder before it reports.
///
/// No clock, no packet of its own: it only puts questions
/// (`node_post_box.dart`), and only where one has just ended.
library;

import 'package:mycelium/identity.dart' show Identity;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_enrolment.dart' show NodeEnrolment; // D-40
import 'package:mycelium/post_box_holder.dart' show Neighbour;
import 'package:mycelium/post_box_proof.dart' show Question;
import 'package:mycelium/post_box_runs.dart'
    show Conversation, HolderEnd, TalkEnd, neighbourKey;
import 'package:mycelium/post_box_way.dart' show BoxWay;

/// At most this many neighbours move up per moment, whatever the number of
/// identities (§8.2).
const int kMoveUpAtMost = 3;

/// Puts one question for one identity (`NodePostBox._collectFor`); the
/// future does not throw.
typedef PutQuestion = Future<int?> Function(
    List<Question> ask,
    List<Neighbour> holders,
    Identity i,
    BoxWay way,
    Set<Identity>? answered,
    String? under,
    HolderEnd? onEnd);

/// The moving up of ONE collection round.
class CollectMoveUp {
  final Node _node;
  final PutQuestion _put;

  /// The questions the round waits for ([everyEnd]); it grows here.
  final List<Future<int?>> _questions;

  /// `address:port` of those that give way: the fixed neighbours, the three
  /// of the list, and whoever moved up. Not the holders of an invitation, of
  /// a join, or named with `collectAlso`.
  final Set<String> _givesWay;

  CollectMoveUp(this._node, this._questions, this._put, List<Neighbour> asked)
      : _givesWay = {for (final n in asked) neighbourKey(n)};

  /// What a neighbour that moves up is asked: the own day values of each
  /// identity and, while their seven days run, its previous ones — nothing
  /// else (§8.2).
  final List<(Identity, List<Question>, Set<Identity>?, String)> _own = [];
  void own(Identity i, List<Question> ask, Set<Identity>? answered, String under) =>
      _own.add((i, ask, answered, under));

  /// The nodes asked at this moment, under whatever value: by their id in
  /// the list, and by every address they had when they were asked — a node
  /// that loses the failed address, or is joined with another entry, stays
  /// the node that was asked.
  final Set<int> _ids = {};
  final Set<String> _addresses = {};
  void asks(Iterable<Neighbour> holders) {
    for (final n in holders) {
      _addresses.add(neighbourKey(n));
      final held = _node.neighbourhood.holding(n.$1, n.$2);
      if (held == null) continue;
      _ids.add(held.id);
      _addresses.addAll(held.addresses.map((a) => a.key));
    }
  }

  final List<Conversation> _ended = [];
  final Set<String> _gone = {};
  int _moved = 0;

  /// A conversation of this round has ended ([HolderEnd]).
  void ended(Conversation t) {
    _ended.add(t);
    final n = t.holder, k = neighbourKey(n);
    if (!_givesWay.contains(k) || _gone.contains(k)) return;
    if (_ended.any((c) => c.answered && neighbourKey(c.holder) == k)) return;
    // Its hop says it did not answer: that counts as a failed address (§8.2
    // "Collecting"), although this node itself has declared nothing.
    if (t.end != TalkEnd.notReached &&
        (_node.neighbourhood.holding(n.$1, n.$2) != null ||
            _node.readiness.dropped.removedAt(n.$1, n.$2) == null)) {
      return; // silent, but not declared failed (§11.3a)
    }
    _gone.add(k); // once per neighbour, however many questions it leaves
    if (_moved >= kMoveUpAtMost) {
      _node.report('collect: $k has failed — nobody moves up, '
          '$kMoveUpAtMost have at this moment (§8.2)');
      return;
    }
    if (!_next(k)) {
      _node.report('collect: $k has failed — nobody moves up, every '
          'neighbour of the list is asked');
    }
  }

  /// Asks the next node of the list in place of [gone]; `false`: none left.
  bool _next(String gone) {
    for (final f in _node.foundNeighbours) {
      final n = (f.address, f.port);
      final held = _node.neighbourhood.holding(f.address, f.port);
      if (_addresses.contains(neighbourKey(n)) ||
          (held != null &&
              (_ids.contains(held.id) ||
                  held.addresses.any((a) => _addresses.contains(a.key))))) {
        continue;
      }
      asks([n]);
      // Only values that do not stand there yet, as at the edge itself; where
      // all of them stand from an earlier round, this node is being asked.
      final fresh = [
        for (final (i, ask, answered, under) in _own)
          if (_node.identities.contains(i) && !_node.postHeld(i))
            if (_node.postBoxDeposit.collectUnasked(n, ask) case final q
                when q.isNotEmpty)
              (i, q, answered, under)
      ];
      if (fresh.isEmpty) continue;
      _givesWay.add(neighbourKey(n));
      _node.report('collect: $gone has failed — ${neighbourKey(n)} moves up '
          '(${++_moved} of $kMoveUpAtMost)');
      for (final (i, q, answered, under) in fresh) {
        _questions.add(_put(
            q, [n], i, const BoxWay.collecting(), answered, under, ended));
      }
      return true;
    }
    return false;
  }
}

/// Waits for every one of [questions], also for those added while it waits:
/// a neighbour that moves up is asked before the question it replaces is
/// reported as ended, so the list has grown by then (§8.2 "the collection
/// ends when it is done as well").
Future<List<int?>> everyEnd(List<Future<int?>> questions) async {
  final counts = <int?>[];
  for (var i = 0; i < questions.length; i++) {
    counts.add(await questions[i]);
  }
  return counts;
}
