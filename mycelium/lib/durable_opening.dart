/// The user opens a channel (v4_2 §16.0 "The stock at an edge", D-126 V3;
/// owner S469 E-30 "f4 a", finding BL-1) — whom the stock question of such
/// an opening goes to, beside the open neighbours that have shown the
/// capability.
///
/// ── WHY ───────────────────────────────────────────────────────────────────
///
/// A neighbour shows the capability only by naming or by answering. One that
/// never happened to name anything to this node was never asked, so it never
/// answered and stayed invisible although it stood in the open set and held
/// the report the user was looking for (73.W2, 73.A1: ten openings, no
/// question).
///
/// ── THE RULE ──────────────────────────────────────────────────────────────
///
/// When the user opens a channel — and at no other edge — the question also
/// goes to the open neighbours not yet asked about that channel in this run:
///   * within the same four ([kStockAskOpenAtMost]) as the capable ones,
///     which come first; a question still running from before counts while it
///     runs, so there are never more than four at once;
///   * once per neighbour, not per address: one that takes the question and
///     stays silent is not asked about the channel again in this run, also
///     not under another address. One the question never reached was not
///     asked; one that answered has shown the capability.
///
/// Within one opening no neighbour is asked twice. Nothing here sends, waits
/// or runs on a clock (`durable_questions.dart` asks); memory only.
library;

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/durable_channel_capability.dart'
    show DurableNodeChannels;
import 'package:mycelium/durable_fetch.dart' show nodeKey;
import 'package:mycelium/durable_node.dart';
import 'package:mycelium/neighbourhood.dart';

class DurableOpenings {
  final DurableNode d;

  /// Channel → the nodes (`address:port`) the current opening has asked or
  /// been answered by. No entry: the last event of the channel was an edge.
  final Map<int, Set<String>> _round = {};

  /// Channel → node asked before it had shown the channel → every name of
  /// that neighbour at the time of the question ([_namesOf]).
  final Map<int, Map<String, Set<String>>> _asked = {};

  DurableOpenings(this.d);

  void begin(int channel) => _round[channel] = {};

  /// An edge asks for [channel] now: the opening is over.
  void end(int channel) => _round.remove(channel);

  bool runs(int channel) => _round.containsKey(channel);

  /// The places of the current opening that are taken: the nodes it asked
  /// and the ones a question [running] goes to. Empty outside an opening.
  Set<String> taken(int channel, Set<String> running) =>
      switch (_round[channel]) {
        final r? => {...r, ...running},
        null => const {},
      };

  /// A question about [channel] goes to [to].
  void asked(int channel, CardAddress to) {
    final k = nodeKey(to);
    _round[channel]?.add(k);
    if (d.isCapableFor(channel, k)) return;
    final n = d.node.neighbourhood.openSet().where((n) => n.knows(to));
    (_asked[channel] ??= {})[k] = {k, for (final x in n) ..._namesOf(x)};
  }

  /// [k] answered a question about [channel]: it has shown the capability
  /// and is asked like every capable neighbour from now on.
  void answered(int channel, String k) {
    _asked[channel]?.remove(k);
    _round[channel]?.add(k);
  }

  /// The question to [k] ended without an answer. One that did not reach it
  /// ([reached] false) leaves it unasked and gives its place back. Returns
  /// whether the opening goes on: a question from before it has ended and
  /// with it a place this opening has not used.
  bool unanswered(int channel, String k, {required bool reached}) {
    if (!reached) _asked[channel]?.remove(k);
    final r = _round[channel];
    if (r == null) return false;
    if (!r.contains(k)) return true;
    if (!reached) r.remove(k);
    return false;
  }

  /// The open neighbours not yet asked about [channel] in this run, the
  /// fixed places first (§11.8.8), each under the address it answered under;
  /// without the ones in [skip], the capable ones and the ones locked out
  /// (§16.0 "Older 4.2 versions").
  List<CardAddress> untried(int channel, Set<String> skip) {
    final out = <CardAddress>[];
    for (final n in d.node.neighbourhood.openSet()) {
      final keys = [for (final a in n.addresses) nodeKey(a.asCardAddress)];
      if (keys.any((k) =>
          skip.contains(k) ||
          d.isCapableFor(channel, k) ||
          d.isFailed(k) ||
          d.caps.isFailed(channel, k))) {
        continue;
      }
      final names = _namesOf(n);
      if (silent(channel).any(names.contains)) continue;
      out.add(n.addresses
          .firstWhere((a) => a.answering, orElse: () => n.first)
          .asCardAddress);
    }
    return out;
  }

  /// Every name of the neighbours that were asked about [channel] and have
  /// not answered.
  Set<String> silent(int channel) =>
      {for (final names in (_asked[channel] ?? const {}).values) ...names};

  /// What a neighbour is recognised by: its number in this run (it survives
  /// a change of address, `Neighbour.id`) and its addresses (they survive
  /// its leaving the list and coming back).
  static Set<String> _namesOf(Neighbour n) => {
        '#${n.id}',
        for (final a in [...n.addresses, ...n.names]) nodeKey(a.asCardAddress),
      };
}
