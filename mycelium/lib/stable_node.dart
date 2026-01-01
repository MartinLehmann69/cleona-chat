/// Which neighbours are STABLE (S457 E-17, B-F1 a: "Standzeit 24 h") — the
/// one selection behind the `.a` of an invitation line (stage 1,
/// `card_stable.dart`) and behind the holders of the own address record
/// (stage 2a, `stable_record_node.dart`); V4.2 §11.7 "stable nodes of our
/// own", §11.9.
///
/// A neighbour is stable when one of its addresses
///  * is confirmed and not stale (§11.8.1) — only such an address is ever
///    passed on (§11.8.1 last paragraph, §11.8.4 "only a neighbour that
///    answers under the address it advertises is passed on");
///  * has stood for at least [kStandingAtLeast] — measured by the persistent
///    first-confirmation stamp ([NeighbourAddress.since], `standing_store.dart`);
///  * is reachable from the open network (the neighbourhood's one address
///    classification, [Neighbourhood.openNetwork]) — a newcomer outside the
///    segment must reach it.
///
/// For strangers (an invitation travels to people the issuer has not
/// accepted) never the device of a contact or an excluded node (§15.2, rule
/// 6.5, `neighbourhood_card.dart`), and not the card's own seat: the card
/// names it already. Of several stable neighbours in the same network — an
/// IPv4 /24, an IPv6 /48 — only the longest-standing one is taken: a block
/// of one network must not take all of them (§23.9.2).
///
/// The rule prefers standing, and §23.9.2 names the price: long-standing
/// reachable nodes are both what a newcomer most wants and what a censor
/// blocks most cheaply. It only chooses what an invitation and the record
/// holders name; it chooses no forwarder, no holder of messages, no seat.
library;

import 'dart:io';

import 'package:mycelium/card_stable.dart' show kStableAtMost;
import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/neighbourhood.dart';

/// B-F1 a: a node counts as stable after 24 h of standing.
const Duration kStandingAtLeast = Duration(hours: 24);

/// One stable neighbour and the address under which it qualified.
typedef Stable = ({Neighbour neighbour, CardAddress address});

/// The network [a] lies in for the "different networks" rule: the first
/// three bytes of an IPv4 address (/24), the first six of an IPv6 (/48).
String networkOf(CardAddress a) {
  final n = a.address.length == 4 ? 3 : 6;
  return [for (final b in a.address.take(n)) b.toRadixString(16)].join('.');
}

/// The address of [x] that makes it stable at [now], IPv4 before IPv6
/// (the reader's neighbour has an IPv4 socket in any case, §11.1), or `null`.
CardAddress? stableAddress(Neighbourhood n, Neighbour x, DateTime now) {
  final pool = [
    for (final a in x.addresses)
      if (a.confirmedEver &&
          now.difference(a.last) < Neighbourhood.staleAfter &&
          !now.difference(a.since).isNegative &&
          now.difference(a.since) >= kStandingAtLeast &&
          n.openNetwork(a.address))
        a
  ];
  for (final t in const [InternetAddressType.IPv4, InternetAddressType.IPv6]) {
    for (final a in pool) {
      if (a.address.type == t) return a.asCardAddress;
    }
  }
  return null;
}

/// Up to [atMost] stable neighbours of [n] at [now], the longest-standing
/// first, one per network. [strangers]: the selection for an invitation —
/// without contact devices, excluded nodes and the card's seat.
///
/// [named] (S467 E-86/E-88, F-20 a): stable nodes that invitation lines this
/// node read named. Where fewer than [atMost] of its own neighbours stand for
/// 24 h — a young device — such a named node fills a place once it has
/// answered THIS node under that address (confirmed, not stale, open
/// network). A deliberate exception to §10.4 "by who names it": a line could
/// name a fleet's nodes; the price is that they may become meeting points of
/// this device's invitations (§8.2) — at worst they drop a deposit, which is
/// where things stood before.
List<Stable> stableNeighbours(Neighbourhood n, DateTime now,
    {int atMost = kStableAtMost,
    bool strangers = true,
    Iterable<CardAddress> named = const []}) {
  bool excluded(Neighbour x) =>
      strangers &&
      (x.fixed || n.isContactDevice(x) || n.neverFixedNeighbour(x));
  final found = <(Stable, DateTime)>[];
  for (final x in n.all) {
    if (excluded(x)) continue;
    final a = stableAddress(n, x, now);
    if (a == null) continue;
    final since = x.addresses.firstWhere((y) => y.asCardAddress.equal(a)).since;
    found.add(((neighbour: x, address: a), since));
  }
  found.sort((p, q) => p.$2.compareTo(q.$2));
  final nets = <String>{};
  final out = [
    for (final (s, _) in found)
      if (nets.add(networkOf(s.address))) s
  ].take(atMost).toList();
  for (final x in n.all) {
    if (out.length >= atMost || named.isEmpty) break;
    if (excluded(x) || out.any((s) => identical(s.neighbour, x))) continue;
    final a = _namedAddress(n, x, now, named);
    if (a != null && nets.add(networkOf(a))) out.add((neighbour: x, address: a));
  }
  return out;
}

/// The address of [x] one of [named] gives, confirmed, not stale and
/// reachable from the open network — no standing required (F-20 a).
CardAddress? _namedAddress(
    Neighbourhood n, Neighbour x, DateTime now, Iterable<CardAddress> named) {
  for (final a in x.addresses) {
    final c = a.asCardAddress;
    if (a.confirmedEver &&
        now.difference(a.last) < Neighbourhood.staleAfter &&
        n.openNetwork(a.address) &&
        named.any((m) => m.equal(c))) {
      return c;
    }
  }
  return null;
}
