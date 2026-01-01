/// The capability of a node PER CHANNEL (v4_2 §16.0 "Older 4.2 versions";
/// S442 B1, owner E-9 "B1=a": "Fähigkeit je Kanal statt je Knoten").
///
/// ── WHY ───────────────────────────────────────────────────────────────────
///
/// Every 4.2 version that answers this class at all holds both system
/// channels (1, 2): a node that showed the capability for one of them holds
/// the other too, so for them the capability is the node's
/// (`DurableNode.isCapable`), as before. A later channel — the moderation
/// channel [kChannelModeration] — is unknown to 4.2.8 and 4.2.9: they pass
/// its identifiers over (`heard`), refuse a deposit in it with `0x94`
/// (`DurableServe.deposit`, "channel not held") and stay silent to a stock
/// question about it (`DurableServe.stockAsk`). A node capable for the
/// system channels says nothing about such a channel.
///
/// ── THE RULE ─────────────────────────────────────────────────────────────
///
/// For a channel with its own capability ([ownCapability]) a node counts as
/// capable only once it showed THAT channel:
///   * it named an identifier of the channel (only a holder names one),
///   * it answered a stock question `0x95` about the channel (`0x96`),
///   * it acknowledged a deposit in the channel (`0x91`).
/// A node that never showed the channel and answered a deposit in it with
/// `0x94`, or took a stock question about it and stayed silent, is not asked
/// about the channel again in this run — "never asked twice, because it
/// never shows the capability" (§16.0). Its capability for the system
/// channels stays untouched, and its silence fails no address: the question
/// to a node that has not shown the channel carries no evidence
/// (`durable_ask.dart`). A deposit in such a channel goes only to nodes that
/// showed it (`durable_candidates.dart`), so a 4.2.9 node costs no `0x94`.
///
/// Memory only, like the node's failed set: after a restart a node that
/// was updated in between is asked again.
library;

import 'dart:async' show scheduleMicrotask;

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/durable_fetch.dart' show nodeKey, nodeKeyParse;
import 'package:mycelium/durable_id.dart';
import 'package:mycelium/durable_node.dart' show DurableNode;
import 'package:mycelium/neighbour.dart' show Neighbour;

/// Optional for a `DurableStock`: a node that showed a channel with a
/// capability of its own ([ownCapability]) can be asked for the first time
/// since the start or the last network change. A deposit in such a channel
/// goes only to a node that has shown it AND answered in this run (§16.7), so
/// the later of the two is an edge for the node's own objects (§16.0 "The
/// stock at an edge", D-212).
abstract interface class DurableChannelShown {
  /// [node]: `address:port`, the seam's node form.
  void channelShown(int channel, String node);
}

/// Whether [channel] has a capability of its own — every channel but the
/// two system channels every capable 4.2 version holds.
bool ownCapability(int channel) =>
    channel != kChannelBugLog && channel != kChannelFeatureRequests;

/// Of [list] (capable nodes, most recent first) at most ONE address per open
/// neighbour of [d] (S469 K-6): §16.0 asks "each of its open NEIGHBOURS", and
/// a neighbour is a node, not an address (§11.8). Until S469 a neighbour known
/// under three addresses got the same question three times and took three of
/// the four places (19.12.2026, bootstrap: 3140 of 6869 stock questions).
///
/// Which one: the address a question already runs to — then the caller sees
/// the neighbour as asked —, else one that answered in this run, else the
/// most recent; one the last question did not reach only when no other is
/// left, so the fallback of an ask still tries the node's other address. It
/// stands where the neighbour's first address stood. An address of no open
/// neighbour passes unchanged (the callers ask only open ones).
List<CardAddress> oneAddressEach(DurableNode d, List<CardAddress> list) {
  final running = {for (final a in d.questions.askedAt) nodeKey(a)};
  final rank = <String, (int, int)>{};
  for (final n in d.node.neighbourhood.openSet()) {
    for (final a in n.addresses) {
      final k = nodeKey(a.asCardAddress);
      rank[k] = (
        n.id,
        running.contains(k) ? 0 : d.questions.unreached(k) ? 3 : a.answering ? 1 : 2,
      );
    }
  }
  final out = <CardAddress>[];
  final place = <int, int>{}; // neighbour → its index in [out]
  for (final c in list) {
    final r = rank[nodeKey(c)];
    final at = r == null ? null : place[r.$1];
    if (at == null) {
      if (r != null) place[r.$1] = out.length;
      out.add(c);
    } else if (r!.$2 < rank[nodeKey(out[at])]!.$2) {
      out[at] = c;
    }
  }
  return out;
}

class DurableChannelCapability {
  DurableChannelCapability({List<CardAddress> Function(List<CardAddress>)? oneEach})
      : _oneEach = oneEach ?? ((l) => l);
  final List<CardAddress> Function(List<CardAddress>) _oneEach;

  /// channel → nodes (`address:port`) that showed it.
  final Map<int, Set<String>> _shown = {};

  /// channel → nodes that never showed it and refused or ignored it.
  final Map<int, Set<String>> _failed = {};

  /// [node] showed [channel]. Nothing to keep for a system channel.
  void shown(int channel, String node) {
    if (!ownCapability(channel)) return;
    (_shown[channel] ??= {}).add(node);
    _failed[channel]?.remove(node);
  }

  /// channel → nodes that showed it and could not be asked for a deposit
  /// since (they have not answered in this run) — [DurableChannelShown] is
  /// still owed for them.
  final Map<int, Set<String>> _due = {};
  bool _watching = false;

  bool _dueAny(bool Function(String node) which) =>
      _due.values.any((d) => d.any(which));

  /// `channel|node` pairs shown in this run, every channel (D-207).
  final Set<String> _inRun = {};

  /// Whether this is the first time in the run that [node] shows [channel].
  bool firstInRun(int channel, String node) => _inRun.add('$channel|$node');

  /// [node] answered a deposit in [channel] with `0x94`, or took a stock
  /// question about it and stayed silent. Locked out for [channel] in this
  /// run only when it never showed the channel; a node that did is no older
  /// version, its `0x94` is a limit (D-123 (10)) and its silence a lost
  /// request (§11.3a). Returns whether [node] is now locked out for it.
  bool failed(int channel, String node) {
    if (!ownCapability(channel) || showed(channel, node)) return false;
    (_failed[channel] ??= {}).add(node);
    return true;
  }

  bool showed(int channel, String node) =>
      _shown[channel]?.contains(node) ?? false;

  bool isFailed(int channel, String node) =>
      _failed[channel]?.contains(node) ?? false;

  /// The nodes of [capable] (the node's capable ones, most recent first) a
  /// stock question about [channel] may go to: for a system channel all of
  /// them; for a channel of its own the ones that showed it first, then the
  /// ones not yet tried for it — the only way a node can show it, when it
  /// holds nothing it could name — and never one locked out for it. One
  /// address per open neighbour ([oneAddressEach]).
  List<CardAddress> askable(int channel, List<CardAddress> capable) {
    if (!ownCapability(channel)) return _oneEach(capable);
    final known = <CardAddress>[], untried = <CardAddress>[];
    for (final c in capable) {
      final k = nodeKey(c);
      if (showed(channel, k)) {
        known.add(c);
      } else if (!isFailed(channel, k)) {
        untried.add(c);
      }
    }
    return _oneEach([...known, ...untried]);
  }
}

/// The node's capability calls with the channel they concern: for a system
/// channel exactly the node's own ones, for a channel of its own the memory
/// above beside them.
extension DurableNodeChannels on DurableNode {
  /// [a] showed [channel] — named it, answered `0x96` or `0x91` for it. The
  /// first time in the run it is asked about [channel] as well (D-207,
  /// §16.0 "The stock at an edge"), and the stock is told once it can be
  /// asked ([holderEdge]) — after the packet at hand is taken in.
  void capableFor(int channel, CardAddress a) {
    final k = nodeKey(a);
    capable(a);
    final known = ownCapability(channel) && showedByNode(channel, k);
    caps.shown(channel, k);
    if (!caps.firstInRun(channel, k)) return;
    questions.firstShown(channel, a);
    if (known || !ownCapability(channel) || stock is! DurableChannelShown) return;
    (caps._due[channel] ??= {}).add(k);
    if (!caps._watching) {
      caps._watching = true;
      node.neighbourhood.observe(
          // It answers no more; back as a hint, only its answer is an edge.
          removed: (gone) {
            for (final x in gone.addresses) {
              final k = nodeKey(x.asCardAddress);
              for (final e in caps._shown.entries) {
                if (e.value.contains(k)) (caps._due[e.key] ??= {}).add(k);
              }
            }
          },
          onConfirmed: (n) {
            final keys = _nodeKeys(nodeKey(n.first.asCardAddress));
            if (caps._dueAny(keys.contains)) scheduleMicrotask(holderEdge);
          },
          joined: () {
            // Only for one of the list: an address gone for good stays owed.
            if (caps._dueAny(_inList)) scheduleMicrotask(holderEdge);
          });
    }
    scheduleMicrotask(holderEdge);
  }

  /// Tells the stock of every channel in which a node that showed it has
  /// become a holder a deposit may ask; [tell] false: only takes note.
  void holderEdge({bool tell = true}) {
    final s = stock;
    if (s is! DurableChannelShown) return;
    for (final e in caps._due.entries.toList()) {
      if (e.value.isEmpty) continue;
      final askable = {for (final h in holders(e.key)) ..._nodeKeys(nodeKey(h))};
      final ready = e.value.where(askable.contains).toList();
      if (ready.isEmpty) continue;
      e.value.removeAll(ready);
      if (tell) (s as DurableChannelShown).channelShown(e.key, ready.first);
    }
  }

  /// An edge of the node (start, network change): all evidence has expired
  /// (§11.8), so every node that showed a channel of its own is owed again —
  /// but for one that answers already: the caller's own edge asks it now.
  void channelEdge() {
    for (final e in caps._shown.entries) {
      (caps._due[e.key] ??= {}).addAll(e.value);
    }
    holderEdge(tell: false);
  }

  Neighbour? _neighbourOf(String k) {
    final a = nodeKeyParse(k);
    return a == null ? null : node.neighbourhood.recognise(a);
  }

  bool _inList(String k) => _neighbourOf(k) != null;

  /// The keys of every address of the neighbour [k] belongs to, and [k].
  Set<String> _nodeKeys(String k) {
    final n = _neighbourOf(k);
    return {k, if (n != null) for (final x in n.addresses) nodeKey(x.asCardAddress)};
  }

  /// Whether the node [k] belongs to showed [channel], under any of its
  /// addresses: a neighbour is a node, not an address (§11.8).
  bool showedByNode(int channel, String k) =>
      !ownCapability(channel) || _nodeKeys(k).any((x) => caps.showed(channel, x));

  /// [a] was reached about [channel] and stayed silent: `failed` for a
  /// system channel; for a channel of its own the lockout covers only that
  /// channel (§16.0 "Older 4.2 versions").
  bool failedFor(int channel, CardAddress a) => !ownCapability(channel)
      ? failed(a)
      : !showedByNode(channel, nodeKey(a)) && caps.failed(channel, nodeKey(a));

  /// Whether [k] showed the capability that counts for [channel].
  bool isCapableFor(int channel, String k) =>
      ownCapability(channel) ? showedByNode(channel, k) : isCapable(k);
}
