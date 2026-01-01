/// "Named by" — which node named an identifier (v4_2 §16.0 "Identifier":
/// "An identifier means 'I hold this object and hand it out' — only a
/// holder names one"). S444 K1 (plan `S444-PLAN-ANSCHLUSS-MODERATION.md`
/// S1).
///
/// The application needs the namer, not only the object:
///   * a reporter's device feeds its report in again at the edges "until it
///     has heard its identifier named by two other nodes" (§16.4 "Reports");
///   * a drawn juror fetches its case from a node that named it and counts
///     who holds it (§16.4 "Pull instead of push", `JurorPull.named`).
///
/// A node names an identifier in a cover packet (`0x05`) and lists it in a
/// stock answer (`0x96`) — both say "I hold it". The transport tells the
/// stock each time it hears one ([durableNamedBy], from `DurableNode.heard`
/// and `DurableNode.want`), before it decides whether to fetch: a
/// namer written off for the day, an identifier held or rejected, a phone
/// on a metered link — the naming is a fact all the same.
///
/// **Traffic:** none. It is a call inside the node on a packet that came
/// anyway; nothing is sent and no clock starts (CLAUDE.md rule 5).
/// **Rate:** a capable neighbour names in every cover packet, so the stock
/// hears the same pair again and again — the implementation keeps it cheap
/// (a set per identifier).
library;

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/durable_fetch.dart' show nodeKey;
import 'package:mycelium/durable_stock.dart';

/// mycelium: optional for a [DurableStock], like [DurableKindFilter].
abstract interface class DurableNamed {
  /// [node] (`address:port`, the seam's node form) named [id].
  void named(DurableId id, String node);
}

DurableNamed? durableNamedOf(DurableStock stock) =>
    stock is DurableNamed ? stock as DurableNamed : null;

/// [from] named [ids]: told to the stock, if it wants to know.
void durableNamedBy(DurableStock stock, Iterable<DurableId> ids, CardAddress from) {
  final n = durableNamedOf(stock);
  if (n == null) return;
  final k = nodeKey(from);
  for (final id in ids) {
    n.named(id, k);
  }
}
