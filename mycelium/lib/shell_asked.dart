/// Another address's link only on proof (V4.2 §11.8.7, D-218).
///
/// The neighbour list is unsigned: a neighbour can name a stranger's address
/// as its own. Until S477 the shell then sent to that address under the
/// neighbour's link and noted the link there; the stranger started a
/// handshake, its link took the place of that link under BOTH addresses, and
/// two honest counterparts displaced each other without end
/// (`smoke_shell_two_addresses.dart`, case 33).
///
/// The rule: where the list joins an address to one with a link, and it holds
/// none itself or one silent for [kLinkSilence], it is asked ONE address
/// question under that link — once per address and link — and what is to be
/// sent there waits one answer wait at most. Only a packet from the address
/// that opens under that link puts it there (`roamReceive`). Without it the
/// address keeps what it has: its own link, or it starts its handshake.
///
/// Where both addresses hold a link, the one with the older link is asked
/// under the newer one: at the join (`node_one_link.dart`), and after a
/// handshake this node called. The second matters when a question was lost:
/// the counterpart, holding one link for this node, puts the new one under
/// both addresses, and what leaves here under the older one is unreadable
/// there (case 36). The called side does not ask: its question would end the
/// replaced key while packets under it are still on their way (case 14).
///
/// **What it costs, named.** One question and its answer (2 × 1200 B) per
/// second address and link; a wrongly named address gets one packet it cannot
/// read. What waits leaves up to [kAnswerDeadline] later. The timer exists
/// only while a question is open (§1.2). Cover never waits: the draw that
/// raises the question is lost, as one that starts a handshake is (§5.1).
///
/// **What it does not cover.** If the question and the one after the
/// handshake are both lost, two links stay until one is renewed; the way back
/// is the two unreadable packets of `kFreshStartLock`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/shell_counterpart.dart' show olderLinks;
import 'package:mycelium/shell_link.dart';
import 'package:mycelium/trace.dart' show traceOn;

/// Sends the one address question to [a]:[port] (`node_one_link.dart`).
typedef AskAddress = void Function(InternetAddress a, int port);

/// One question whose answer is awaited: the link it left under, where it
/// went, and the end of the wait.
class _Question {
  _Question(this.under, this.a, this.port, this.end);
  final Link under;
  final InternetAddress a;
  final int port;
  final Timer end;
}

class AskedLinks {
  AskedLinks(this._links, this._running, this._waiting, this._silent, this._under,
      this._send, this._done, this._report);
  final Map<String, Link> _links;

  /// The running handshakes of the shell, by address.
  final Map<String, Object> _running;

  /// The packets that wait for a link, by address — the shell's own (§20.2).
  final Map<String, List<Uint8List>> _waiting;
  final bool Function(Link) _silent;

  /// Runs its second argument so that the packet it sends leaves under the link.
  final void Function(Link l, void Function() ask) _under;
  final bool Function(Uint8List p, InternetAddress a, int port) _send;
  final HopEnd? Function() _done;
  final void Function(String) _report;
  final Map<String, _Question> _open = {};

  /// What waited is leaving: it has had its one answer wait and raises no
  /// further question.
  bool _leaving = false;

  /// Set by the node; without it nothing is asked and nothing waits.
  AskAddress? ask;

  /// The link a packet to [w] leaves under (`null`: none, a handshake is
  /// due), and whether it is held for an answer instead. [payload] `null` is
  /// cover: held means lost for it. [others]: the other addresses the list
  /// holds for the node of [w].
  (Link?, bool) link(String w, InternetAddress a, int port, Iterable<String> others,
      Uint8List? payload) {
    // The link asked under is gone (expired, replaced): no answer can come.
    if (_open[w] case final q? when !_links.containsValue(q.under)) _end(w);
    final own = _links[w];
    if (own != null && (payload == null || !_silent(own))) return (own, false);
    if (!_open.containsKey(w)) {
      // Behind a handshake to [w], running or waiting its turn, packets wait
      // as they are: its answer decides, a question beside it adds nothing.
      if (_leaving || _running.containsKey(w) || _waiting.containsKey(w)) return (own, false);
      Link? best;
      for (final o in others) {
        final l = _links[o];
        if (l == null || identical(l, own) || (best != null && l.born <= best.born)) continue;
        if (own != null && (l.born <= own.born || _silent(l))) continue;
        best = l;
      }
      final by = ask;
      if (best == null || by == null || !_put(w, best, a, port, by)) return (own, false);
    }
    // After the question: a packet that waits already would hold it back too
    // (`Splitter.send` asks `Shell.holds`).
    if (payload != null) _waiting.putIfAbsent(w, () => []).add(Uint8List.fromList(payload));
    return (null, true);
  }

  /// Asks the addresses of [node] that hold a link older than its newest one,
  /// through [by] (else [ask]).
  void older(Iterable<(InternetAddress, int)> node, [AskAddress? by]) {
    final f = by ?? ask;
    if (f == null) return;
    olderLinks(_links, node, (l, a, p) => _put(shellWho(a, p), l, a, p, f));
  }

  /// The one question to [w] under [under]; `false`: asked under it before.
  bool _put(String w, Link under, InternetAddress a, int port, AskAddress by) {
    if (!under.asked.add(w)) return false;
    // Bounded (§20.2): a neighbour may name ever new addresses.
    if (under.asked.length > kLinksAtMost) under.asked.remove(under.asked.first);
    // What waits already behind an earlier question keeps its end.
    final end = _open[w]?.end ?? Timer(kAnswerDeadline, () => _end(w));
    _open[w] = _Question(under, a, port, end);
    if (traceOn) _report('TRACE shell $w asked under the link of another address of its node (§11.8.7)');
    _under(under, () => by(a, port));
    return true;
  }

  /// Whether an answer from [w] is awaited.
  bool waits(String w) => _open.containsKey(w);

  /// Whether [w] was asked under [under]: a packet from there under it is the
  /// proof, however late it comes — only the waiting has an end.
  bool answers(String w, Link? under) => under?.asked.contains(w) ?? false;

  /// A packet from [w] was read under the link that stands there now. If it
  /// was asked under that link, the wait is over; the mark goes, so that an
  /// address the cap ([capLinks]) takes later is asked again.
  void heard(String w) {
    final l = _links[w];
    if (l == null || !l.asked.remove(w)) return;
    if (identical(_open[w]?.under, l)) _end(w);
  }

  /// What waited at [w] leaves: under the link that stands there now, or it
  /// starts the handshake to [w] (`Shell.send`).
  void _end(String w) {
    final q = _open.remove(w);
    if (q == null) return;
    q.end.cancel();
    final waited = _waiting.remove(w);
    if (waited == null) return;
    _leaving = true;
    try {
      for (final p in waited) {
        _send(p, q.a, q.port);
      }
    } finally {
      _leaving = false;
    }
    if (!_waiting.containsKey(w)) _done()?.call(q.a, q.port, false);
  }

  void clear() {
    for (final q in _open.values) {
      q.end.cancel();
    }
    _open.clear();
  }
}
