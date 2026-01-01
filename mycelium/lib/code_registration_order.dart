/// Which sending a `0x25` answers (V4.2 §8.1 "How a node learns codes",
/// §11.3a; S472 L5-14).
///
/// A `0x25` names day and piece only. Several sendings can wait at one
/// address under the same day and piece: a list superseded another, a piece
/// was repeated, or a neighbour came back under a new entry. The neighbour
/// answers each `0x24` it reads once, so the answers are counted off in the
/// order of the sendings: a `0x25` belongs to the oldest sending still
/// unanswered there. Until S472 it went to whatever list was in force — a
/// late answer of a neighbour that had restarted since confirmed a list the
/// neighbour never read, and that list was not repeated.
///
/// A lost sending stays in the count and takes the next answer; the piece
/// behind it is then repeated by the transport like any other (§11.3a).
/// Nothing is sent and nothing is timed here.
library;

import 'package:mycelium/silence.dart' show kSendingsAtMost;

class AnswerOrder {
  /// `address:port|day/piece` -> the rounds of the unanswered sendings,
  /// oldest first.
  final Map<String, List<Object>> _waiting = {};

  /// Round -> `day/piece` -> where its last sending went, and how many went
  /// there.
  final Map<Object, Map<String, (String, int)>> _last = Map.identity();

  /// Round -> the `address:port|day/piece` a `0x25` came under while the
  /// round waited there and that was counted for an older sending.
  final Map<Object, Set<String>> _passed = Map.identity();

  /// A sending of [round] for [key] (`day/piece`) goes to [at]
  /// (`address:port`).
  void sent(String at, String key, Object round) {
    (_waiting['$at|$key'] ??= []).add(round);
    final of = _last[round] ??= {};
    final l = of[key];
    of[key] = (at, l != null && l.$1 == at ? l.$2 + 1 : 1);
  }

  /// The round whose sending a `0x25` from [at] for [key] answers; `null`:
  /// no sending waits there.
  Object? answered(String at, String key) {
    final l = _waiting['$at|$key'];
    if (l == null || l.isEmpty) return null;
    final first = l.removeAt(0);
    for (final later in l) {
      (_passed[later] ??= {}).add('$at|$key');
    }
    return first;
  }

  /// The piece [key] of [round] and its repeats went to an address that
  /// answered meanwhile, each answer counted for an older sending: that
  /// address has not failed (§11.3a), the piece ends unanswered (§8.1).
  bool spared(String key, Object round) {
    final l = _last[round]?[key];
    return l != null &&
        l.$2 >= kSendingsAtMost &&
        (_passed[round]?.contains('${l.$1}|$key') ?? false);
  }

  /// Forgets what no round in force waits for.
  void forgetUnless(bool Function(Object round) live) {
    _waiting.removeWhere((_, l) => !l.any(live));
    _last.removeWhere((r, _) => !live(r));
    _passed.removeWhere((r, _) => !live(r));
  }
}
