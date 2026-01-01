/// S457 measurement of large groups and channels (owner E-14 "carry out 10
/// measurements", E-17; plan `mycelium/berichte/S457-MESSPLAN-GROSSE-GRUPPEN.md`
/// M-2, M-4, M-5, M-8; brought onto main S462 E-2): the packets of the
/// shared key (V4.2 §16.2.5) that leave and reach ONE node, per kind — the
/// deposit `0x60`/`0x61`, the collection `0x62`–`0x67` with its relay
/// `0x26`/`0x27` (§8.1), and the nudge `0x68` as the ladder sends it (one
/// packet per step that started, §7.1).
///
/// A packet counts as its parts of [kMaxPayload] (§11), as §5.6 computes.
/// Only the beta network counts and writes ([traceOn]); nothing is sent and
/// nothing is decided here. A line is written only where the caller asks for
/// it at an event of its own (a post, a collection, an edge) — never on a
/// clock (§1.2, CLAUDE.md rule 5).
///
/// [mark] remembers the counters under a key; [since] gives the difference
/// as one line and forgets the key. At most [_marksAtMost] keys are held,
/// the oldest gives way.
library;

import 'dart:typed_data';

import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/split.dart' show kMaxPayload;
import 'package:mycelium/trace.dart' show traceOn;

const int _marksAtMost = 64;

class ChannelCount {
  /// kind → packets that left this node.
  final Map<int, int> sent = {};

  /// kind → packets that reached this node.
  final Map<int, int> received = {};

  final Map<String, (Map<int, int>, Map<int, int>)> _marks = {};

  /// Whether counting and its lines are on (beta network only).
  bool get on => traceOn;

  static int _parts(int length) =>
      length <= 0 ? 0 : (length + kMaxPayload - 1) ~/ kMaxPayload;

  static bool _ours(int kind) =>
      kinds.isCollectRelay(kind) ||
      (kind >= kinds.kChannelHold && kind <= kinds.kChannelNudge);

  void _add(Map<int, int> to, Uint8List p, int times) {
    if (!traceOn || p.isEmpty || !_ours(p[0]) || times <= 0) return;
    to[p[0]] = (to[p[0]] ?? 0) + _parts(p.length) * times;
  }

  /// [p] left this node once.
  void out(Uint8List p) => _add(sent, p, 1);

  /// [p] reached this node.
  void into(Uint8List p) => _add(received, p, 1);

  /// A nudge [p] the ladder sent on [steps] steps (§16.2.5 step 3: steps 1
  /// and 3 in parallel, each one sending).
  void nudged(Uint8List p, int steps) => _add(sent, p, steps);

  /// Remembers the counters under [key].
  void mark(String key) {
    if (!traceOn) return;
    _marks.remove(key);
    _marks[key] = (Map.of(sent), Map.of(received));
    while (_marks.length > _marksAtMost) {
      _marks.remove(_marks.keys.first);
    }
  }

  /// The packets since [mark] of [key] as one line, `null` without a mark
  /// (or off). Forgets the key.
  String? since(String key) {
    final m = _marks.remove(key);
    if (m == null || !traceOn) return null;
    final o = _diff(sent, m.$1), i = _diff(received, m.$2);
    return 'channel count: out ${_text(o)}, in ${_text(i)} — '
        '${_sum(o) + _sum(i)} packet(s) at this node';
  }

  /// The sum of the packets since [mark] of [key] without forgetting it,
  /// `(out, in)`; `(0, 0)` without a mark.
  (int, int) peek(String key) {
    final m = _marks[key];
    if (m == null) return (0, 0);
    return (_sum(_diff(sent, m.$1)), _sum(_diff(received, m.$2)));
  }

  static Map<int, int> _diff(Map<int, int> now, Map<int, int> then) => {
        for (final e in now.entries)
          if (e.value != (then[e.key] ?? 0)) e.key: e.value - (then[e.key] ?? 0)
      };

  static int _sum(Map<int, int> m) => m.values.fold(0, (s, n) => s + n);

  static String _text(Map<int, int> m) {
    final keys = m.keys.toList()..sort();
    return '{${[
      for (final k in keys) '0x${k.toRadixString(16).padLeft(2, '0')} ${m[k]}'
    ].join(', ')}} = ${_sum(m)}';
  }
}
