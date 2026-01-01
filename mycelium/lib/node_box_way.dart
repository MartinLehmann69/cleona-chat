/// The way of post-box packets at a node (V4.2 §8.2 "A holder does not learn
/// the sender"): which neighbours can be a hop, and when one may be given a
/// packet. The rules of the way itself stand in `post_box_way.dart`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/code_registration_former.dart';
import 'package:mycelium/code_send.dart' show liveFirst, possibleHops, sameNodeBy;
import 'package:mycelium/neighbour.dart' as nb;
import 'package:mycelium/node.dart';
import 'package:mycelium/own_segment.dart' show withinOwnSegment;
import 'package:mycelium/post_box_holder.dart' show Neighbour;
import 'package:mycelium/post_box_way.dart';

CardAddress _card(Neighbour n) =>
    CardAddress(Uint8List.fromList(n.$1.rawAddress), n.$2);
Neighbour _pair(CardAddress c) => (InternetAddress.fromRawAddress(c.address), c.port);

/// The way of [k]'s post-box packets — one per node, made with its splitter.
PostBoxWay nodeBoxWay(Node k) => PostBoxWay(
    send: (p, to) => k.rawSend(p, _card(to)),
    possible: (way, holders) =>
        _possible(k, way, holders, k.neighbourhood.openSet()),
    further: (way, holders) => _possible(k, way, holders, [
          for (final n in k.neighbourhood.all)
            if (n.addresses.any((a) => a.answering)) n
        ]),
    registered: (hop) => _registered(k, hop),
    codesAt: (holder) => _codesAt(k, holder),
    // §8.2 "Last resort": an address of the own segment is reached only by a
    // hop that is itself reached there.
    reaches: (hop, holder) =>
        !withinOwnSegment(holder.$1) || withinOwnSegment(hop.$1),
    nodeOf: (n) => k.readiness.nodeOf(n.$1, n.$2),
    ownAddress: (hop) => _ownAddress(k, hop),
    report: k.report);

/// The nodes this device registers its codes with now (§8.1): the fixed
/// neighbours, and after a recovery the former ones (§13.2.1).
List<nb.Neighbour> _targets(Node k) {
  final fixed = k.neighbourhood.fixedNeighbours;
  return [...fixed, ...k.codeRoute.formerTargets(fixed)];
}

bool _codesAt(Node k, Neighbour holder) {
  final node = k.readiness.nodeOf(holder.$1, holder.$2);
  return _targets(k).any((t) =>
      t.has(holder.$1, holder.$2) ||
      t.addresses.any((a) => k.readiness.nodeOf(a.address, a.port) == node));
}

/// The neighbours that could be a hop, best first (§8.2 with §8.1 "No node
/// may be both hops"): the fixed ones, then those of [open] that hold no seat
/// and are no contact's device. A vote takes only the latter, a question for
/// post only nodes that hold this device's codes.
List<Neighbour> _possible(
    Node k, BoxWay way, List<Neighbour> holders, List<nb.Neighbour> open) {
  final n = k.neighbourhood;
  final same = sameNodeBy(k.readiness.nodeOf);
  bool isOne(nb.Neighbour x, Iterable<CardAddress> of) =>
      of.any((c) => x.knows(c) || same(x, c));
  final taken = [...holders.map(_card), ...way.named];
  final barred = way.barred;
  final (:viaFixed, :viaOpen) = possibleHops(
      fixed: way.kind == BoxWayKind.vote
          ? const []
          : way.kind == BoxWayKind.collecting
              ? _targets(k)
              : n.fixedNeighbours,
      open: way.kind == BoxWayKind.collecting
          ? const []
          : liveFirst(open, k.linkLive),
      reach: (x) {
        final answered = k.readiness.answeringAddress(x);
        for (final a in [if (answered != null) answered, ...x.addresses]) {
          if (k.speaks(a.address)) return a.asCardAddress;
        }
        return null;
      },
      named: (x) => isOne(x, taken) || (barred?.call(x) ?? false),
      recipient: (x) => isOne(x, way.at),
      contact: n.isContactDevice);
  final seen = <String>{};
  return [
    for (final a in [...viaFixed, ...viaOpen].map(_pair))
      if (seen.add(k.readiness.nodeOf(a.$1, a.$2))) a,
  ];
}

/// A fixed neighbour gets a packet once it acknowledged this network's
/// registration (`0x25`, §8.2) — an event at the end of a running round, no
/// clock. Any other hop needs none: it relays what carries its own proof.
Future<bool> _registered(Node k, Neighbour hop) {
  final t = _targets(k).where((t) => t.has(hop.$1, hop.$2)).firstOrNull;
  if (t == null) return Future.value(true);
  final done = Completer<bool>();
  k.codeRoute.registration.whenAnswered(t, done.complete);
  return done.future;
}

/// This device's address as the question names it: the confirmed public one
/// (§7.3), otherwise the unspecified address of the hop's family with the
/// own port — a hop answers to the address it saw, whatever stands here.
CardAddress _ownAddress(Node k, Neighbour hop) =>
    k.publicAddress ??
    CardAddress(Uint8List(hop.$1.rawAddress.length), k.port);
