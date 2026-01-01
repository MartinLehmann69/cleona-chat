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

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/durable_fetch.dart' show nodeKey;
import 'package:mycelium/durable_id.dart';
import 'package:mycelium/durable_node.dart' show DurableNode;

/// Whether [channel] has a capability of its own — every channel but the
/// two system channels every capable 4.2 version holds.
bool ownCapability(int channel) =>
    channel != kChannelBugLog && channel != kChannelFeatureRequests;

class DurableChannelCapability {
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
  /// holds nothing it could name — and never one locked out for it.
  List<CardAddress> askable(int channel, List<CardAddress> capable) {
    if (!ownCapability(channel)) return capable;
    final known = <CardAddress>[], untried = <CardAddress>[];
    for (final c in capable) {
      final k = nodeKey(c);
      if (showed(channel, k)) {
        known.add(c);
      } else if (!isFailed(channel, k)) {
        untried.add(c);
      }
    }
    return [...known, ...untried];
  }
}

/// The node's capability calls with the channel they concern: for a system
/// channel exactly the node's own ones, for a channel of its own the memory
/// above beside them.
extension DurableNodeChannels on DurableNode {
  /// [a] showed [channel] — named it, answered `0x96` or `0x91` for it.
  void capableFor(int channel, CardAddress a) {
    capable(a);
    caps.shown(channel, nodeKey(a));
  }

  /// [a] was reached about [channel] and stayed silent: `failed` for a
  /// system channel; for a channel of its own the lockout covers only that
  /// channel (§16.0 "Older 4.2 versions").
  bool failedFor(int channel, CardAddress a) => ownCapability(channel)
      ? caps.failed(channel, nodeKey(a))
      : failed(a);

  /// Whether [k] showed the capability that counts for [channel].
  bool isCapableFor(int channel, String k) =>
      ownCapability(channel) ? caps.showed(channel, k) : isCapable(k);
}
