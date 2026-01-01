/// The late answer to a handshake (V4.2 §11.8.7, D-177): "A handshake whose
/// answer wait and repeats ran out (§11.3a) still takes its answer until 30 s
/// after it began, unless a link to that address was set up meanwhile; it
/// sends nothing more in that time, and whether the address failed is still
/// judged by §11.3a alone."
///
/// WHY (S457 GC-3, `berichte/S457-RCA-GROUP-C.md` "GC-3 in q8"): a counterpart
/// under load answered flight 1 seconds after this side had given the
/// handshake up. Its answer was dropped, while the counterpart had already
/// moved its key to that link: nothing it sent opened here, the unreadable
/// packets started the next handshake, and the loop ran for 110 s.
///
/// What it holds: per address (`shellWho` form) the starts given up there,
/// each with the time it began. Memory only (§11.6), like the running start —
/// the ephemeral secrets live up to 30 s longer. Nothing here sends a packet
/// or starts a timer; an entry leaves when its answer completes it, when a
/// link is set up under its address ([linked]), when it is 30 s old (checked
/// at the next use), or when the shell closes.
///
/// Bound (§20.2): at most [kLinksAtMost] addresses — the address whose last
/// start was given up longest ago goes. Per address the 30 s bound the
/// count: a start with repeats is given up after [kAttempts] answer waits, a
/// one-shot fresh start at most once per [kFreshStartLock].
///
/// Order in `Shell._onPacket`: asked only after the running starts and
/// `answerElsewhere` (D-92 A.2) found nothing, so a running handshake and the
/// tie rule of `Shell._answer` keep their way. Like a running start, the
/// answer is bound to its start, not to an address: from another address
/// under the same port it is the answer all the same.
library;

import 'dart:typed_data';

import 'package:mycelium/shell_link.dart' show Link, kLinksAtMost;
import 'package:mycelium/shell_start.dart' show Start, complete, kUniform;

/// How long after its beginning a given-up start still takes its answer
/// (§11.8.7) — the bound of §11.3 "30 s after the transmission began".
const Duration kLateAnswerFor = Duration(seconds: 30);

class LateAnswers {
  LateAnswers(this._now);
  final DateTime Function() _now;

  /// When each start began; weak, so a start that completed costs nothing.
  final Expando<DateTime> _began = Expando<DateTime>();
  final Map<String, List<Start>> _given = {};

  /// [b] was just created (`Shell._start`); returns it.
  Start began(Start b) {
    _began[b] = _now();
    return b;
  }

  /// The answer wait and repeats of [b] under [w] ran out (§11.3a), or its
  /// one answer wait as a one-shot start. `null` (nothing ran) keeps nothing.
  void gaveUp(String w, Start? b) {
    if (b == null || _began[b] == null) return;
    final l = _given.remove(w) ?? <Start>[];
    l.add(b);
    _given[w] = l; // the most recent address goes last
    _prune();
    while (_given.length > kLinksAtMost) {
      _given.remove(_given.keys.first);
    }
  }

  /// A link was set up: it stands under every address of [links] that holds
  /// [n]. A start given up at such an address no longer takes its answer.
  void linked(Map<String, Link> links, Link n) {
    for (final e in links.entries) {
      if (identical(e.value, n)) _given.remove(e.key);
    }
  }

  /// [p] from [w] answered no running start: the given-up start it answers,
  /// under [w] first, then under another address with the same [port]
  /// (D-92 A.2) — its address and the link key; the start leaves. `null`
  /// if none within [kLateAnswerFor] fits.
  (String, Uint8List)? take(String w, Uint8List p, int port) {
    _prune();
    if (_given.isEmpty) return null;
    final tail = ':$port';
    for (final a in [w, ..._given.keys.where((k) => k != w && k.endsWith(tail))]) {
      final l = _given[a];
      if (l == null) continue;
      for (final b in l) {
        final k = complete(b, p);
        if (k == null) continue;
        l.remove(b);
        if (l.isEmpty) _given.remove(a);
        return (a, k);
      }
    }
    return null;
  }

  /// The shares (the first [kUniform] bytes) of the answers that set up a
  /// link here → when. The counterpart answers every repeat of a flight 1
  /// with the same packet (`Shell._answer`): where its first answer takes
  /// longer than one answer wait, as many copies follow as there were
  /// repeats. They open under no link, and until S469 two of them counted as
  /// "two packets that open under no key" (§11.8.7): a second handshake
  /// beside the link just agreed (S469 RCA30).
  ///
  /// A share is drawn fresh for every answer, so nothing else carries it; a
  /// copy somebody replays is discarded as well. Bound (§20.2): at most
  /// [kLinksAtMost], each for [kLateAnswerFor].
  final Map<String, DateTime> _taken = {};
  static String _share(Uint8List p) => String.fromCharCodes(p, 0, kUniform);

  /// [p] was the answer that set up a link.
  void took(Uint8List p) {
    final now = _now();
    _taken.removeWhere((_, t) => now.difference(t) > kLateAnswerFor);
    _taken[_share(p)] = now;
    while (_taken.length > kLinksAtMost) {
      _taken.remove(_taken.keys.first);
    }
  }

  /// Whether [p] is a copy of an answer already taken.
  bool again(Uint8List p) => switch (_taken[_share(p)]) {
        final t? => _now().difference(t) <= kLateAnswerFor,
        _ => false,
      };

  void clear() {
    _given.clear();
    _taken.clear();
  }

  void _prune() {
    final now = _now();
    for (final a in _given.keys.toList()) {
      final l = _given[a]!
        ..removeWhere((b) => now.difference(_began[b]!) > kLateAnswerFor);
      if (l.isEmpty) _given.remove(a);
    }
  }
}
