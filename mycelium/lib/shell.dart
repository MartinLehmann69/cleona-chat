/// The shell — the pairwise wrapping around EVERY packet on the data port.
///
/// WHAT FOR: V4.2 §4.2 (link confidentiality "an additional shell underneath"
/// sealing); §5.5 rule 3 (every cover packet sealed pairwise, filled or
/// empty). Between [Wire] and `split.dart`: **1200 B, always, without a
/// single plaintext byte** — cover and a part of 1 to 1170 B look the same.
///
/// ```
/// data packet, 1200 B:
///   nonce  12 B ‖ AEAD_{k_direction}( length u16 2 B ‖ payload ‖ zeros ) 1188 B
/// ```
///
/// Filling inside the seal may be zero; in the handshake not (`shell_start.dart`).
///
/// WHAT THIS COSTS: one handshake per neighbour (2400 B out, 1200 B back,
/// one round trip; waiting packets lie here meanwhile); 30 B per packet;
/// renewal only after a pause (§11.6: real traffic after silence AND an own
/// real sending pause, [renewDue]; before the last repeat of a request to a counterpart
/// silent for more than 2 s, [renewIfSilent]) — never by cover. **No protection
/// against replay** here; the layers above discard duplicates (§9.2).
///
/// **Not WHO the neighbour is:** the handshake is anonymous; the envelope decides that. A moved
/// neighbour is found under its old link (`shell_roam.dart`), a node under several addresses
/// holds one link (`shell_counterpart.dart`, D-92), by one handshake (`shell_one_start.dart`).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:cleona/core/link/link_kdf.dart';
import 'package:mycelium/wire.dart';
import 'package:mycelium/shell_start.dart';
import 'package:mycelium/shell_asked.dart';
import 'package:mycelium/shell_counterpart.dart';
import 'package:mycelium/shell_link.dart';
import 'package:mycelium/shell_late_answer.dart';
import 'package:mycelium/shell_one_start.dart';
import 'package:mycelium/shell_replaced.dart';
import 'package:mycelium/shell_roam.dart';
import 'package:mycelium/trace.dart' show traceOn;

class Shell implements PacketRoute {
  final PacketRoute _bottom;
  final void Function(String) _report;

  /// Deadline from [kLinkSilence]; set differently only for probes (120 s are too long there).
  final Duration silence;

  /// The clock for [Link.heard]/[Link.last]; probes pass a simulated one.
  final DateTime Function() _now;

  final Map<String, Link> _links = {};
  late final DroppedForRenewal _renewal = DroppedForRenewal(runs: (w) => _one.busy(w)); // §11.8.7, D-163, D-201 (`shell_replaced.dart`)
  late final UnopenedTrace _unopened = UnopenedTrace(_now); // S425 N5-1 trace
  final Map<String, Start> _running = {};
  late final LateAnswers _late = LateAnswers(_now); // §11.8.7, D-177: given-up starts still take their answer for 30 s
  final Map<String, List<Uint8List>> _waiting = {};
  final Map<String, Unclear> _unclear = {};
  final Map<String, (Uint8List, Uint8List)> _answered = {};
  final Map<String, DateTime> _freshStartLast = {};
  final Map<String, Timer> _deadlines = {};
  final Map<String, int> _attempt = {};
  late final OneStart _one = OneStart(_links, _running, _attempt, _same); // §11.8.7: no second handshake to one node (R-4006)
  late final AskedLinks asked = AskedLinks(_links, _running, _waiting, _silent, (l, f) { _under = l; try { f(); } finally { _under = null; } }, send, () => onHopEnd, _report); // §11.8.7, D-218: another address's link only on proof
  /// Running fresh starts ([_freshStart]): WITHOUT repetition, counted by [kFreshStartConcurrent] (C-12).
  /// A real send wish meeting one makes it its own ([_start]); one deadline each (S397-2).
  final Set<String> _oneShot = {};

  void Function(Uint8List packet, InternetAddress from, int fromPort)? _further;
  bool _to = false;

  /// Counters for probes and the network statistics (§25) — read only.
  int handshakesStarted = 0, handshakesDone = 0, dropped = 0;
  int get unclearKept => _unclear.length; // addresses with a kept packet ([kUnclearAtMost])
  HopEnd? onHopEnd; // §20.2: how a handshake with waiting packets ended (`split.dart` attach)
  Silent? onSilent; // §11.3a: a handshake and its repeats without an answer — the address failed (`shell_link.dart`)
  Silent? onHeard; // §11.8.6: a packet opened under this address's own link
  Moved? onMoved; // §11.8.6: opened under ANOTHER address's link (`shell_roam.dart`)
  Silent? onCalled; // §11.8.6: a handshake from there set up a link here
  Silent? onSelf; // D-92 A.4: the own flight 1 came back — that address is this node
  SameNode? sameNode; // §11.8.7, D-92 A.3: one link per counterpart (`shell_counterpart.dart`)
  /// A move (`shell_roam.dart`): [to] borrows [old]'s link; `false` if none ([roamEnd]: the path request ended; unanswered, it goes back).
  bool roamValidate(InternetAddress to, int toPort, InternetAddress old, int oldPort) =>
      roamLend(_links, shellWho(to, toPort), shellWho(old, oldPort));
  void roamEnd(InternetAddress to, int toPort, InternetAddress old, int oldPort, {bool answered = false}) =>
      roamUnlend(_links, shellWho(to, toPort), shellWho(old, oldPort), answered: answered);
  Iterable<String> _same(InternetAddress a, int p) => [for (final o in sameNode?.call(a, p) ?? const []) shellWho(o.$1, o.$2)];
  bool sameCounterpart(InternetAddress a, int ap, InternetAddress b, int bp) => oneLink(_links, shellWho(a, ap), shellWho(b, bp)); // D73B-2

  Shell(this._bottom,
      {void Function(String)? report, this.silence = kLinkSilence, DateTime Function()? clock})
      : _report = report ?? ((String s) => stderr.writeln(s)),
        _now = clock ?? DateTime.now {
    _bottom.listen(_onPacket);
  }

  /// Whether a key stands towards [target]:[targetPort], heard within [silence].
  bool stands(InternetAddress target, int targetPort) =>
      !(_links[shellWho(target, targetPort)]?.heard ?? DateTime(0))
          .isBefore(_now().subtract(silence));

  /// Before the last repeat of a post box request (S469 K-1; a restarted holder is back before, by [companion]): a
  /// link not heard for > [kCompanionAfter] is dropped, so a gone counterpart ends `unreachable` (S399 step 4).
  void renewIfSilent(InternetAddress target, int targetPort) {
    final w = shellWho(target, targetPort);
    final l = _links[w];
    if (l == null || _now().difference(l.heard) <= kCompanionAfter) return;
    if (nodeOther(_links, w, _same(target, targetPort), _silent)) return; // another link of this node stands: no second handshake (K-2)
    linkDrop(_links, l, _renewal.dropping(l, _answered.remove, request: true)); // nothing re-sent under the new key (§11.3a, S407)
    _report('Shell: $w silent for > 2 s — new handshake for a request');
    if (traceOn) _report(_unopened.keys.renewed(w, l)); // S431 L6C-1F05: packets under the dropped key
  }

  bool _silent(Link l) => _now().difference(l.heard) > silence;
  Link? _under; // K-5: the link of the one packet [asked] sends, whatever link its address holds
  void askOlder(Iterable<(InternetAddress, int)> node, AskAddress ask) => asked.older(node, ask); // at the join (`node_one_link.dart`)

  /// Whether packets to [target]:[targetPort] wait for a handshake.
  bool holds(InternetAddress target, int targetPort) => _waiting.containsKey(shellWho(target, targetPort));

  @override
  bool send(Uint8List payload, InternetAddress target, int targetPort) =>
      _send(payload, target, targetPort, cover: false);

  /// The path of the cover stream (§5.1: own buffer, no path to delivery).
  ///
  /// Never kept, never waits (S391, E3): without a key it triggers the handshake (or the
  /// question of [asked]) and is itself lost; with a key, however old, it never renews (F29-A).
  bool sendCover(Uint8List payload, InternetAddress target, int targetPort) =>
      _send(payload, target, targetPort, cover: true);

  bool _send(Uint8List payload, InternetAddress target, int targetPort,
      {required bool cover}) {
    if (_to) return false;
    if (payload.length > kPayloadAtMost) {
      _report('Shell: ${payload.length} B do not fit into a shell '
          '(at most $kPayloadAtMost) — not sent');
      return false;
    }
    if (_under case final u?) return _bottom.send(pack(payload, u.sendKey), target, targetPort); // no companion, nothing changes here
    final w = shellWho(target, targetPort);
    final others = _same(target, targetPort);
    final (l, held) = asked.link(w, target, targetPort, others, cover ? null : payload); // §11.8.7, D-218
    if (held) return !cover;
    if (l != null) {
      final now = _now();
      // Cover and keep-alive never renew (F29-A, V4.2 §11.6); real traffic only after a
      // sending pause ([renewDue]), and not while another link of the node lives (K-2).
      if (cover || !renewDue(l, now, silence) || nodeLives(_links, others, _silent)) {
        l.last = now;
        if (!cover) l.lastReal = now; // own cover is no sign of life (S406 V-1)
        // Cover is never kept — nothing waits on it, and a repeated cover
        // packet would be a pattern on the wire. Empty payload likewise.
        if (!cover && payload.isNotEmpty) {
          companion(l, now, () => _to || _links[w] != l || // F28-1
              _bottom.send(pack(Uint8List(0), l.sendKey), target, targetPort), trace: traceOn ? (s) => _report('TRACE shell single packet to $w: $s') : null);
        }
        return _bottom.send(pack(payload, l.sendKey), target, targetPort);
      }
      // Expired ([kLinkSilence]): first gone, then new. What went out under the old key is
      // NOT sent again (S407): the one repeat path is the silence rule of §11.3a.
      linkDrop(_links, l, _renewal.dropping(l, _answered.remove)); // under every address (D-92)
      _report('Shell: key to $w has been unconfirmed for ${silence.inSeconds} s '
          '— new handshake');
    }
    // Cover: nothing waits for it, but flight 1 is repeated like every packet that
    // expects an answer (§11.3a). Else: held without eviction ([HopEnd]).
    if (!cover) _waiting.putIfAbsent(w, () => []).add(Uint8List.fromList(payload));
    // Not while a handshake to another address of this node waits for its first answer (`shell_one_start.dart`).
    if (!_one.heldBack(w, target, targetPort, cover: cover, trace: traceOn ? _report : null)) _start(w, target, targetPort);
    return !cover;
  }

  @override
  void listen(void Function(Uint8List packet, InternetAddress from, int fromPort) onPacket) =>
      _further = onPacket;

  /// Ends the own timers; the [Wire] stays with the caller.
  void close() {
    _to = true;
    for (final t in _deadlines.values) { t.cancel(); }
    for (final m in [_deadlines, _running, _waiting, _unclear]) { m.clear(); }
    _oneShot.clear(); _renewal.clear(); _late.clear(); _one.clear(); asked.clear();
  }

  // ── Sending ─────────────────────────────────────────────────────────────

  /// [withRetry] `false` means: ONE attempt — how the recipient starts
  /// ([_freshStart]); a repetition would amplify (4 packets for 2), and if no
  /// answer comes the counterpart keeps sending ([kFreshStartLock]).
  /// A one-shot start gets ONE deadline, then it is forgotten (the ratio stays
  /// 1); a real send wish meeting it makes it an ordinary one with repetition.
  void _start(String w, InternetAddress target, int targetPort,
      {bool withRetry = true}) {
    if (_running.containsKey(w)) {
      if (withRetry && _oneShot.remove(w)) {
        _attempt[w] = 1;
        _deadline(w, target, targetPort);
      }
      return;
    }
    final b = _late.began(beginShellHandshake());
    _running[w] = b;
    _attempt[w] = 1;
    handshakesStarted++;
    if (traceOn) _report('TRACE shell handshake to $w started${withRetry ? "" : " (one attempt)"}');
    flight1(_bottom, b, target, targetPort, _report);
    if (withRetry) {
      _deadline(w, target, targetPort);
      return;
    }
    _oneShot.add(w);
    _deadlines[w]?.cancel();
    _deadlines[w] = Timer(kAnswerDeadline, () {
      _deadlines.remove(w);
      if (!_oneShot.remove(w)) return; // answered or upgraded
      _late.gaveUp(w, _running[w]); _forget(w); _renewal.end(w, _one.busy); // ended without a link: the key a renewal dropped goes too (§11.8.7)
      _release(); // Not repeated (§11.6), so nothing is declared failed (§11.3a).
    });
  }

  /// What waited behind another address's handshake goes on (`shell_one_start.dart`).
  void _release() => _one.release(_waiting, send, _startFresh, onHopEnd);

  void _deadline(String w, InternetAddress target, int targetPort) {
    _deadlines[w]?.cancel();
    _deadlines[w] = Timer(kAnswerDeadline, () {
      _deadlines.remove(w);
      final b = _running[w]; if (b == null) return; // done or given up
      final n = (_attempt[w] ?? 1) + 1;
      if (n > kAttempts) { _late.gaveUp(w, b); return _fail(w, target, targetPort, 'does not answer'); }
      _attempt[w] = n;
      flight1(_bottom, b, target, targetPort, _report);
      _deadline(w, target, targetPort);
      _release(); // the first flight 1 stayed unanswered: the node's other addresses wait no longer
    });
  }

  void _forget(String w) {
    _running.remove(w); _oneShot.remove(w); _attempt.remove(w); _deadlines.remove(w)?.cancel();
  }

  /// [w]'s start ended without a link: the address has failed (§11.3a).
  void _fail(String w, InternetAddress target, int targetPort, String why, {bool self = false}) {
    if (self) onSelf?.call(target, targetPort);
    _forget(w); _renewal.end(w, _one.busy, links: self ? null : _links, gone: _answered.remove, report: _report); // the key a renewal dropped leaves with the failed handshake, or its link stands again (§11.8.7, D-201)
    final q = _waiting.remove(w);
    dropped += q?.length ?? 0;
    _report('Shell: $w $why — ${q?.length ?? 0} packet(s) '
        'dropped; other steps of the ladder keep running');
    if (q != null) onHopEnd?.call(target, targetPort, true);
    onSilent?.call(target, targetPort);
    _release();
  }

  // ── Receiving ───────────────────────────────────────────────────────────

  void _onPacket(Uint8List p, InternetAddress from, int fromPort) {
    // On the data port lies NOTHING other than a shell. Whatever has a
    // different length is foreign traffic, not an old format.
    if (p.length != kShellSize) return;
    final w = shellWho(from, fromPort);
    final l = _links[w];
    if (l != null) {
      final content = unpack(p, l.receiveKey);
      if (content != null) {
        heardUnder(_links, l, w, _now()); // §11.8.7: the first packet under the new key ends the replaced one
        onHeard?.call(from, fromPort); // authenticated: only under this address's key
        // Empty = cover; it does not go upwards (§5.1).
        if (content.isNotEmpty) _further?.call(content, from, fromPort);
        return;
      }
    }
    if (openReplaced(l, _renewal, p, w, (c) => _further?.call(c, from, fromPort), traceOn ? _report : null, [for (final o in _same(from, fromPort)) _links[o]])) return; // §11.8.7, D-163: read; no `heard`, no [onHeard], no roaming, no fresh start
    // D-92 A.5, once per key: "nothing arrived" is not "nothing opened".
    if (traceOn && l != null && l.unopenedFirst()) _report('TRACE shell packet from $w does not open under the key that stands there');
    if (_late.again(p)) { if (traceOn) _unopened.decided(w, 'a copy of the answer that set up a link — discarded', _report); return; } // §11.8.7: no packet "under no key" (S469 RCA30)
    final b = _running[w], k = b == null ? null : complete(b, p);
    // §11.8.7: the answer is bound to its handshake, not to an address (D-92 A.2).
    final x = k != null ? (w, k) : answerElsewhere(_running, p, w, fromPort);
    if (x != null) {
      final t = whoAddress(x.$1)!;
      _forget(x.$1); _late.took(p);
      return _setUp(x.$1, x.$2, caller: true, target: t.$1, targetPort: t.$2, also: w);
    }
    final y = _late.take(w, p, fromPort); // §11.8.7, D-177: a given-up start's late answer; nothing sent, §11.3a untouched
    if (y != null) { _late.took(p); final t = whoAddress(y.$1)!; return _setUp(y.$1, y.$2, caller: true, target: t.$1, targetPort: t.$2, also: w); }
    // A moved counterpart's packet opens under its old link (§11.8.6): read
    // as any packet; only the answer to the path request adopts the address
    // (tried under a dead key too: unreadable means under none, §11.8.7).
    final moved = l != null || onMoved != null || asked.waits(w) ? roamOpen(_links, p, w) : null;
    final old = moved == null ? null : whoAddress(moved);
    if (old != null) {
      if (readOlder(_links, w, moved!, l, _same(from, fromPort), _silent, p, (c) => _further?.call(c, from, fromPort), traceOn ? _report : null)) return; // K-4
      final m = onMoved; // joined by the list, or the path request decides
      roamReceive(_links, w, moved, l, _same(from, fromPort),
          m == null ? null : () => m(old.$1, old.$2, from, fromPort), () { _onPacket(p, from, fromPort); asked.heard(w); }, asked: asked.answers(w, _links[moved]));
      return;
    }
    if (traceOn) { final t = _unopened.note(w, _links.length); if (t != null) _report(t); _unopened.keys.match(p, w, _report, standing: _links.containsKey(w), running: _running.containsKey(w)); }
    _assemble(w, p, from, fromPort);
  }

  /// A packet that was neither a data packet nor an expected answer: it can
  /// be part A or part B of a foreign flight 1. Which of the two
  /// is decided only by the counterpart piece — therefore collecting and not
  /// guessing (`ordnen` in `shell_start.dart`).
  void _assemble(String w, Uint8List p, InternetAddress from, int fromPort) {
    final u = unclearFor(_unclear, w); // bounded, the oldest goes (§20.2)
    final old = u.last;
    final pair = old == null ? null : sort(old, p);
    if (pair != null) {
      _unclear.remove(w);
      _answer(w, pair.$1, pair.$2, from, fromPort);
      return;
    }
    // [p] fits nothing kept: IT is now the half a flight 1 may complete, what was kept goes
    // ([Unclear], S401). Every SECOND such packet: nonsense, or a counterpart that still knows
    // us — indistinguishable, so we answer with as many packets as came in ([kFreshStartLock]).
    u.last = p;
    u.first = !u.first;
    if (!u.first) { _freshStart(w, from, fromPort); } else if (traceOn) { _unopened.decided(w, 'kept as one half of a flight 1, waits for the other', _report); } // S469 ZG-2
  }

  void _freshStart(String w, InternetAddress from, int fromPort) {
    // §11.8.7: "open under no key" — a link that does not open them is no
    // key for them (D-92 A.1); until S412 it stopped the heal (RCA B-1).
    if (_running.containsKey(w)) { if (traceOn) _unopened.decided(w, 'two halves that do not fit — no fresh start, an own handshake runs', _report); return; }
    if (_oneShot.length >= kFreshStartConcurrent) { if (traceOn) _unopened.decided(w, 'two halves that do not fit — no fresh start, $kFreshStartConcurrent run already', _report); return; } // own: not (C-12)
    final now = _now();
    _freshStartLast
        .removeWhere((_, t) => now.difference(t) > kFreshStartLock);
    if (_freshStartLast.containsKey(w)) { if (traceOn) _unopened.decided(w, 'two halves that do not fit — no fresh start, one ran within the lock', _report); return; }
    _freshStartLast[w] = now;
    _startFresh(w, from, fromPort); if (traceOn) _unopened.decided(w, 'two halves that do not fit — fresh start (one attempt)', _report);
  }

  /// The fresh start itself, now or after the handshake it waited for ([_release]).
  void _startFresh(String w, InternetAddress from, int fromPort) {
    if (_one.heldBack(w, from, fromPort, fresh: true, trace: traceOn ? _report : null)) return;
    if (_oneShot.length >= kFreshStartConcurrent) { _renewal.end(w, _one.busy); return; } // the bound holds after a wait too
    _start(w, from, fromPort, withRetry: false);
  }

  void _answer(String w, Uint8List partA, Uint8List partB,
      InternetAddress from, int fromPort) {
    final uniformA = Uint8List.sublistView(partA, 0, kUniform);
    final mine = startOf(_running, uniformA), to = mine == null ? null : whoAddress(mine); // own flight 1 back
    // D-92 A.4: remembered until a network change ([onSelf]).
    if (to != null) return _fail(mine!, to.$1, to.$2, 'is this node itself (own handshake back from $w)', self: true);

    // Tie: both started at the same time. The decision is made by the
    // smaller Elligator share, and in the same way on BOTH sides — otherwise
    // both set up a link and neither matches the other.
    final own = _running[w];
    if (traceOn && own != null) _report('TRACE shell tie with $w: both started, ${smaller(own.uniform, uniformA) ? "the own handshake (sending ${_attempt[w]} of $kAttempts) wins (smaller share), its flight 1 is set aside" : "its handshake wins (smaller share), its flight 1 is answered"}');
    if (own != null && smaller(own.uniform, uniformA)) return;

    // Repetition of the same flight 1 (flight 2 got lost): the same
    // answer once more. A NEW key would be the error — the
    // counterpart could already have set up the old one.
    final old = _answered[w];
    if (old != null && equal(old.$1, uniformA)) {
      _bottom.send(old.$2, from, fromPort); if (traceOn) _unopened.decided(w, 'flight 1 repeated — the same answer again', _report);
      return;
    }

    final a = answerShellHandshake(partA, partB);
    if (a == null) { if (traceOn) _unopened.decided(w, 'not a valid flight 1 — not answered', _report); return; }
    _forget(w);
    _answered[w] = (a.uniformCaller, a.packet);
    _bottom.send(a.packet, from, fromPort);
    _setUp(w, a.key, caller: false, target: from, targetPort: fromPort);
    onCalled?.call(from, fromPort); if (traceOn) _unopened.decided(w, 'flight 1 answered — link set up', _report);
  }

  void _setUp(String w, Uint8List linkKey,
      {required bool caller,
      required InternetAddress target,
      required int targetPort,
      String? also}) {
    // The caller sends under `cell/init` and listens on `cell/resp`, the
    // callee the other way round: two directions never share a
    // nonce space (`link_kdf.dart`).
    final init = LinkKdf.deriveCellKeyInit(linkKey);
    final resp = LinkKdf.deriveCellKeyResp(linkKey);
    final n = Link(caller ? init : resp, caller ? resp : init, _now())..beside.addAll(_running.keys);
    final gave = !traceOn ? null : (Link o, List<String> at) => _report(_unopened.keys.replaced(o, at, caller ? 'caller' : 'callee', [for (final a in at) if (a != w && a != also && _running.containsKey(a)) a])); // S426 AVM-M1, S427 AVM-K1
    linkPutAlso(_links, w, also, n, _renewal, gave); // under every address of the counterpart (D-92); the replaced key (§11.8.7)
    handshakesDone++; _late.linked(_links, n); // §11.8.7: a link set up there ends the late answer (D-177)
    if (traceOn) _report(_unopened.keys.setUp(n, w, caller ? 'caller' : 'callee'));
    capLinks(_links, _answered.remove, !traceOn ? null : (k, l, e) => _report(_unopened.keys.dropped(k, l, e)));
    final q = _waiting.remove(w);
    for (final n in q ?? const <Uint8List>[]) { send(n, target, targetPort); }
    if (q != null) onHopEnd?.call(target, targetPort, false);
    if (caller) asked.older([(target, targetPort), ...?sameNode?.call(target, targetPort)]);
    _release();
  }
}
