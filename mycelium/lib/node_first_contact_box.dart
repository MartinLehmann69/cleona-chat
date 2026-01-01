/// First contact through the post box — proposal E (V4.2 §8.2, §15.1,
/// §15.6; owner approval 28.09.2026).
///
/// A `cleona:2:` line carries the issuer's bundle and `pk_inv`; the requester
/// needs no bundle round trip and leaves its request (2) under the
/// invitation value `dayValue(pk_inv)` while the issuer is off. Three things
/// make that work, and they stand here:
///
///  * **the requester's step 4** — a line join's request carries its
///    invitation value in the ladder's target and is left there, the card's
///    neighbour first — the holder the issuer asks (`node_step_four.dart`,
///    [depositNamed]; OP-20, S398);
///  * **the issuer's questions** — at each collection, per invitation that
///    still accepts, its value, proven with the `pk_inv` pair
///    ([invitationQuestions], [invitationHolders]);
///  * **the mark "collected"** — a request from a post box is no evidence of
///    an address: the address it "came from" is the holder's
///    ([feedCollected], read in `node_invitation.dart`).
///
/// No clock: the questions ride on the edges of `node_post_box.dart`.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/identity.dart';
import 'package:mycelium/invitation_box_values.dart' show distressLiving;
import 'package:mycelium/neighbourhood.dart' show Neighbourhood;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_post_box.dart';
import 'package:mycelium/pair.dart' show dayValue;
import 'package:mycelium/post_box_deposit.dart'
    show Neighbour, Question, kAtMostValues;
import 'package:mycelium/post_box_holders.dart';

extension NodeFirstContactBox on Node {
  /// Whether the packets being fed right now came out of a post box.
  bool get feedingCollected => _collected[this] == true;

  /// Feeds [pieces] collected from a post box, as if they had just arrived
  /// from [holder] — flagged as collected while they are fed. [Node.feed] is
  /// synchronous, so the mark covers exactly these pieces.
  void feedCollected(List<Uint8List> pieces, Neighbour holder) {
    _collected[this] = true;
    try {
      for (final s in pieces) {
        feed(s, holder.$1, holder.$2, withoutReturnRoute: true);
      }
    } finally {
      _collected[this] = null;
    }
  }

  /// §8.2 "collection ends" (D-152): the application does not take the
  /// piece being fed right now — the bound of §16.2.2 ("A frame can arrive
  /// before the role it needs"). Its deletion is not acknowledged; it stays
  /// with its holder and is collected again at a later edge. Outside a
  /// feed of collected pieces it does nothing.
  void collectedNotTaken() {
    if (feedingCollected) _notTaken[this] = true;
  }

  /// Feeds ONE collected [piece] ([feedCollected]); `false` when the
  /// application did not take it ([collectedNotTaken]).
  bool feedCollectedTaken(Uint8List piece, Neighbour holder) {
    _notTaken[this] = null;
    try {
      feedCollected([piece], holder);
      return _notTaken[this] != true;
    } finally {
      _notTaken[this] = null;
    }
  }

  /// The candidates of a deposit, one per NODE, in their order: [named]
  /// first where usable, then the own holders ranked (§8.2; OP-19 parts A/B,
  /// S398). The first three are addressed, the rest stand in for a holder
  /// that fails (S407-VB20). [at]: the recipient's own addresses — no node of them holds, named or
  /// own: the recipient never asks itself. This node may be one of the
  /// [named]: a sender that is itself a fixed neighbour of the recipient is a
  /// holder the recipient asks (§8.2 "First the recipient's fixed
  /// neighbours"), and it holds without the wire (`postBoxSend`,
  /// `node_split.dart`; S407-VB20).
  ///
  /// [notNamed]: node identifiers (hex) of the recipient's node in its
  /// current run (§14.7, D-169) — no address that named one of them in an
  /// answer holds, under whatever address this node knows it.
  List<Neighbour> holdersNamedFirst(List<CardAddress> named,
      {List<CardAddress> at = const [], List<String> notNamed = const []}) {
    final not = [
      for (final c in at)
        (InternetAddress.fromRawAddress(Uint8List.fromList(c.address)), c.port),
    ];
    final away = {for (final (a, p) in not) readiness.nodeOf(a, p)};
    // A named holder that is one of the own neighbours takes the address of
    // that node that answered in this run (§6.2, §11.8; field 09.10.2026).
    final live = [
      for (final c in named)
        switch (readiness.answeringFor(
            InternetAddress.fromRawAddress(Uint8List.fromList(c.address)),
            c.port)) {
          (final a, final p) => CardAddress(Uint8List.fromList(a.rawAddress), p),
        },
    ];
    bool namedAway(Neighbour a) =>
        notNamed.contains(readiness.nodeNamedBy('${a.$1.address}:${a.$2}'));
    return [
      for (final a in depositHolders(
          live,
          ownHolders(not: not, n: neighbourhood.all.length),
          (a) =>
              speaks(a.$1) &&
              Neighbourhood.possible(a.$1, a.$2) &&
              !away.contains(readiness.nodeOf(a.$1, a.$2)),
          node: (a) => readiness.nodeOf(a.$1, a.$2),
          atMost: null))
        if (!namedAway(a)) a,
    ];
  }

  /// Leaves [content] under [value] with [named] holders first, none at
  /// [at]; a holder that fails gives way to the next candidate (§8.2). Does
  /// not throw (see [NodeDeposit.deposit]).
  Future<(bool done, int acknowledged)> depositNamed(
      Uint8List content, Uint8List value, List<CardAddress> named,
      {List<CardAddress> at = const [],
      List<String> notNamed = const [],
      bool Function()? ended,
      Uint8List? sending}) {
    final c = holdersNamedFirst(named, at: at, notNamed: notNamed);
    return deposit(content, value,
        withWhom: c.take(kDepositHolders).toList(),
        reserve: c.skip(kDepositHolders).toList(),
        ended: ended,
        sending: sending);
  }

  /// The questions under which [i]'s invitation post boxes are collected:
  /// per invitation that still accepts (standing or in its grace period,
  /// §15.3 — the window a request in a post box may take), its value with
  /// the `pk_inv` pair; at most [kAtMostValues] per question.
  List<List<Question>> invitationQuestions(Identity i) {
    final pairs = [
      for (final e in i.invitations.accepting())
        if (e.box case final b?) b, // random per invitation (E-A4)
    ];
    final List<Question> all = [
      for (final p in pairs) (value: dayValue(p.pk), pair: p),
    ];
    return [
      for (var k = 0; k < all.length; k += kAtMostValues)
        all.sublist(k, k + kAtMostValues > all.length ? all.length : k + kAtMostValues),
      // §13.4.3: the seven values of a living distress call in ONE question.
      for (final (_, r) in distressLiving(i)) r.question,
    ];
  }

  /// Whom those questions ask: [neighbours] (the collection's), plus the
  /// neighbour each accepting invitation's card named — the holder a
  /// requester leaves post with first — and the holders a living distress
  /// call names (§13.4.3).
  List<Neighbour> invitationHolders(Identity i, List<Neighbour> neighbours) =>
      holdersJoin(neighbours, [
        for (final n in [
          for (final e in i.invitations.accepting())
            if (e.cardNeighbour case final n?) n,
          for (final (_, r) in distressLiving(i)) ...r.holders,
        ])
          (InternetAddress.fromRawAddress(Uint8List.fromList(n.address)), n.port),
      ]);
}

final Expando<bool> _collected = Expando<bool>('feedingCollected');
final Expando<bool> _notTaken = Expando<bool>('collectedNotTaken');
