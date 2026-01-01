/// One handshake at a time per counterpart (V4.2 §11.8.7, S469 R-4006).
///
/// "A node holds one link per counterpart." An address its list joins to a
/// neighbour that holds a link is asked under it first (`shell_asked.dart`);
/// that needs a link that STANDS. Until S469, while the first handshake still
/// ran, the next address of the same node started one of its own: two keys,
/// of which the counterpart keeps the newer, and whole transmissions under
/// the older one were lost (`smoke_shell_two_addresses.dart`, 12 and 13).
///
/// The rule here: while the handshake to one address of a node waits for the
/// answer to its FIRST flight 1, another address of that node starts none.
///
/// * The link is set up: what waited under the other address goes on at once
///   ([release]) — it is asked under that link and waits for the answer.
/// * The first answer wait ([kAnswerDeadline]) passes unanswered, or the
///   handshake ends before: the other address begins its own. It does not
///   wait for the repeats too — a path that lives would stay shut for 3.2 s
///   behind a dead one. Several waiting addresses begin one after the other
///   by the same rule, as RFC 8305 staggers its connection attempts.
/// * A fresh start (`Shell._freshStart`) holds others back and waits like
///   any other: two unreadable packets on each of two paths would otherwise
///   make the two keys again. It does not wait where its address holds a
///   link the running handshake will not replace — that link is dead, and
///   only a handshake there heals it.
/// * Cover never waits: the draw is lost, as it is without a key.
///
/// **What it costs, named.** No packet, no clock of its own, nothing new on
/// the wire (4.2.8 and later see an ordinary handshake). A live address
/// behind a dead one of the same node opens one answer wait (800 ms) later
/// per dead address tried before it. Packets wait for the handshake as
/// before (§20.2): none is evicted, and the waiting addresses are addresses
/// the list joins.
///
/// **What it does not cover.** Two handshakes still overlap when the first
/// flight 1 or its answer is lost or takes longer than one answer wait, when
/// both nodes start at the same time over different addresses, and when the
/// list does not join the addresses.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/shell_link.dart';
import 'package:mycelium/shell_start.dart' show Start;

/// One address that waits for the handshake to [holder].
class _Wait {
  _Wait(this.holder, this.address, this.port, this.dead);
  final String holder;
  final InternetAddress address;
  final int port;

  /// The links of the node that stood when a fresh start began to wait —
  /// they opened nothing, so none of them is the link waited for.
  final List<Link> dead;
}

class OneStart {
  OneStart(this._links, this._running, this._attempt, this._same);
  final Map<String, Link> _links;
  final Map<String, Start> _running;
  final Map<String, int> _attempt;

  /// The other addresses of the node (`Shell._same`, `shellWho` form).
  final Iterable<String> Function(InternetAddress a, int port) _same;
  final Map<String, _Wait> _waits = {};

  /// Whether a handshake to [w] runs or waits for its turn.
  bool busy(String w) => _running.containsKey(w) || _waits.containsKey(w);

  /// Whether [o]'s handshake runs and its first answer wait is not over.
  bool _first(String o) => _running.containsKey(o) && _attempt[o] == 1;

  /// `true`: no handshake to [w] now, one to another address of the same
  /// node waits for its first answer. [w] then waits for it, unless [cover].
  /// [fresh]: for a fresh start, which waits only where the running
  /// handshake also replaces the link [w] holds. [trace]: tracing only.
  bool heldBack(String w, InternetAddress a, int port,
      {bool cover = false, bool fresh = false, void Function(String)? trace}) {
    if (_running.containsKey(w)) return false;
    if (_waits.containsKey(w)) return true;
    for (final o in _same(a, port)) {
      if (!_first(o)) continue;
      final l = _links[w];
      if (fresh && l != null && !identical(l, _links[o])) return false;
      if (cover) return true;
      _waits[w] = _Wait(o, a, port, fresh ? _standing(w, a, port) : const []);
      trace?.call('TRACE shell handshake to $w waits for the one to $o (same node, §11.8.7)');
      return true;
    }
    return false;
  }

  /// The links that stand under [w] and the other addresses of its node.
  List<Link> _standing(String w, InternetAddress a, int port) => [
        for (final k in [w, ..._same(a, port)])
          if (_links[k] case final l?) l
      ];

  /// Whether the link [x] waited for stands.
  bool _stands(String w, _Wait x) => _standing(w, x.address, x.port)
      .any((l) => !x.dead.any((d) => identical(d, l)));

  /// A handshake was answered, passed its first answer wait or ended: every
  /// address whose wait is over goes on. Its [waiting] packets go through
  /// [send] again — under the link that stands now, or they start (or wait
  /// for) the next handshake; [done] is told when they left. Without packets
  /// it was a fresh start: [start] begins it unless the link stands.
  void release(
      Map<String, List<Uint8List>> waiting,
      void Function(Uint8List p, InternetAddress a, int port) send,
      void Function(String w, InternetAddress a, int port) start,
      HopEnd? done) {
    for (final e in _waits.entries.toList()) {
      final w = e.key, x = e.value;
      if (!identical(_waits[w], x)) continue; // gone on meanwhile
      final stands = _stands(w, x);
      if (!stands && _first(x.holder)) continue;
      _waits.remove(w);
      final q = waiting.remove(w);
      if (q == null) {
        if (!stands) start(w, x.address, x.port);
        continue;
      }
      for (final p in q) {
        send(p, x.address, x.port);
      }
      if (!waiting.containsKey(w)) done?.call(x.address, x.port, false);
    }
  }

  void clear() => _waits.clear();
}
