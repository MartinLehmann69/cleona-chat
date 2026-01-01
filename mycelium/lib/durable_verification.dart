/// The verification state of a durable-object channel (v4_2 §25.8, §16.0) —
/// read off the answers to the stock question at an edge
/// (`durable_questions.dart`), never asked for on its own.
///
/// | State | When |
/// |---|---|
/// | [DurableVerificationState.unknown] | before the first edge at which at least two neighbours whose addresses differ in the `/24` (IPv4) or `/48` (IPv6) answered |
/// | [DurableVerificationState.complete] | at the last such edge every answer said "same" (the state roots matched) |
/// | [DurableVerificationState.diverging] | at the last such edge at least one answer carried a list (the roots differed) |
///
/// The third state is normative (§16.0): a node says "I don't know" instead
/// of a "no badge" it cannot substantiate. An edge that does not reach two
/// distinct prefixes leaves the last state as it was.
///
/// The class state (§25.8 "the comparison state is displayed, not the
/// hash") is the count of "same" and "different" answers at the current
/// edge ([DurableVerification.sameAt], [DurableVerification.differentAt]).
///
/// No clock, no packet: it only counts answers that arrive anyway (§25.10).
library;

import 'package:mycelium/card_address.dart' show CardAddress;

enum DurableVerificationState { unknown, complete, diverging }

/// The `/24` of an IPv4 address or the `/48` of an IPv6 address, as a key.
String durablePrefixOf(CardAddress a) {
  final bytes = a.address.length == 4 ? 3 : 6;
  return [
    a.address.length,
    for (var i = 0; i < bytes; i++) a.address[i],
  ].join('.');
}

class _Edge {
  /// Prefix → whether every answer from that prefix said "same".
  final Map<String, bool> byPrefix = {};
  int same = 0;
  int different = 0;
}

class DurableVerification {
  final Map<int, _Edge> _current = {};
  final Map<int, DurableVerificationState> _state = {};

  /// A new edge (§16.0 "The stock at an edge"): counting starts afresh;
  /// the settled state of the last edge stays until this one settles.
  void edge() => _current.clear();

  /// An answer to the stock question for [channel] from [from].
  void answer(int channel, CardAddress from, {required bool same}) {
    final e = _current.putIfAbsent(channel, _Edge.new);
    same ? e.same++ : e.different++;
    final p = durablePrefixOf(from);
    e.byPrefix[p] = (e.byPrefix[p] ?? true) && same;
    if (e.byPrefix.length < 2) return;
    _state[channel] = e.byPrefix.values.every((s) => s)
        ? DurableVerificationState.complete
        : DurableVerificationState.diverging;
  }

  DurableVerificationState stateOf(int channel) =>
      _state[channel] ?? DurableVerificationState.unknown;

  /// "Same" answers at the current edge; `null` before any answer.
  int? sameAt(int channel) => _current[channel]?.same;
  int? differentAt(int channel) => _current[channel]?.different;
}
