/// The acknowledgement's way (V4.2 §9.2, D-44; S399 step 3).
///
/// > The acknowledgement takes the way the message came; it is left in a post
/// > box only when the message was collected from one.
///
/// Until S399 this rule stood nowhere and a "sign of life" did its work in
/// hiding: an acknowledgement went up the whole ladder, and a packet from the
/// sender paused its post box step before the offset ran out (S398 draft,
/// §3). With the sign of life gone, the way is said here, from how the
/// message arrived:
///
/// | message came | acknowledgement takes |
/// |---|---|
/// | directly, from an address | step 1, to that address |
/// | under a code (step 3) | step 3, under the reverse code |
/// | collected from a post box | steps 1, 3 and 4 |
///
/// A held-back acknowledgement (§9.4 Q1) takes the way its message came: the
/// way is kept when it is held back ([NodeReceipt.receiptWays]). Only when that
/// is no longer known — after a restart, or beyond [kHeldWaysAtMost] — it takes
/// steps 1 and 3 and never the post box: §9.2 allows the post box only for
/// collected post, and at the edges of §9.3 the sender sends again what is
/// neither acknowledged nor placed; the duplicate is acknowledged anew.
///
/// **A stock of copies gets one receipt per edge** (§9.2 "exactly one packet",
/// S411). A post box can hold many copies of one message: its sender seals it
/// anew each time it sends it again (§9.3), and a holder keeps each. Field log
/// 30.10.2026: four identifiers, 966 arrivals in four minutes, each answered
/// with a sealed 7786 B receipt on steps 3 and 4 — the phone's queue took 16
/// more minutes. Any receipt covers every copy, so within one collection edge
/// (§8.2) the first answers them all; a copy at a later edge is answered again,
/// as the sender that sent it again may have lost the first. Only collected
/// post: a copy that came directly or under a code is a sending that waits.
///
/// **One left in a post box is owed until two holders hold it** (§9.2; S477
/// F-1). The holders delete a collected message as soon as it is taken over
/// (§8.2), and its sender, who saw it placed, never sends it again (§9.3): an
/// acknowledgement lost after that — the process ended, or no two holders took
/// it — would be lost for good. So the application keeps it on disk from the
/// moment the message is fed ([NodeReceipt.receiptWay]) until its placing
/// succeeded ([NodeReceipt.receiptLeaves]), and has it left again at the edges
/// of §8.2 ([NodeReceipt.receiptOwedAgain]). Only one with a display mark;
/// without one the application's own delivery receipt is stored and sent again.
///
/// Its own file for the line budget of `node.dart`.
library;

import 'dart:typed_data';

import 'package:mycelium/card.dart';
import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/ladder.dart' show Shipment, Target;
import 'package:mycelium/message.dart' show Messages;
import 'package:mycelium/message_receipt.dart' show owedReceipt;
import 'package:mycelium/node.dart';
import 'package:mycelium/node_first_contact_box.dart' show NodeFirstContactBox;
import 'package:mycelium/node_helpers.dart' show hexFrom;
import 'package:mycelium/post_box_proof_of_work.dart' show sendingSeed;

/// At most this many held-back acknowledgements keep their way per node
/// (§20.1: every buffer has a declared bound). Set, not measured; the oldest
/// falls out and then takes steps 1 and 3.
const int kHeldWaysAtMost = 256;

/// At most this many collected messages per edge are remembered as answered
/// (§20.1: every buffer has a declared bound; a holder hands out 100 per value,
/// 7 values, per identity). Set, not measured; the oldest falls out, and a
/// further copy of it is answered once more.
const int kAnsweredPerEdgeAtMost = 1024;

typedef _Way = ({bool collected, bool underCode, CardAddress? origin});

final Expando<Map<String, _Way>> _held = Expando('held-back receipt ways');
final Expando<_Way> _replay = Expando('held-back receipt way being sent');
final Expando<Set<String>> _answered = Expando('collected, answered at this edge');

/// How many placings of an owed acknowledgement run right now. Bounded by the
/// placings a node runs at all (`kDepositsAtMost`): each counted one holds one.
final Expando<Map<String, int>> _placing = Expando('owed acknowledgements being placed');

String _owedKey(Address from, Address to, Uint8List identifier) =>
    '${hexFrom(from.identifier)}|${hexFrom(to.identifier)}|${hexFrom(identifier)}';

extension NodeReceipt on Node {
  /// A collection edge of §8.2: copies from now on are answered again.
  void receiptEdge() => _answered[this]?.clear();

  /// Wires [n] so that a held-back acknowledgement keeps the way its message
  /// came and takes it when the application sends it later.
  Messages receiptWays(Messages n) {
    final held = _held[this] ??= {};
    final answered = _answered[this] ??= <String>{};
    n.receiptDue = (identifier, sender) {
      if (!feedingCollected) return true;
      final key = '${hexFrom(n.me.address.identifier)}|'
          '${hexFrom(sender.identifier)}|${hexFrom(identifier)}';
      if (!answered.add(key)) return false;
      while (answered.length > kAnsweredPerEdgeAtMost) {
        answered.remove(answered.first);
      }
      return true;
    };
    n.onHeld = (identifier, origin) {
      // The FIRST copy's way (§7.1: the same message comes by several steps;
      // the first to arrive came the fastest way). Measured S399 finding 9:
      // with the last copy's way the receipt went by step 3 only, although
      // the message had come directly.
      held.putIfAbsent(hexFrom(identifier),
          () => (collected: feedingCollected, underCode: feedingUnderCode, origin: origin));
      while (held.length > kHeldWaysAtMost) {
        held.remove(held.keys.first);
      }
    };
    n.heldBack = (identifier, send) {
      final w = held.remove(hexFrom(identifier));
      if (w == null) return send(null);
      _replay[this] = w;
      try {
        send(w.origin);
      } finally {
        _replay[this] = null;
      }
    };
    return n;
  }

  /// The [Target] of an acknowledgement to [identifier]: [three] the
  /// contact's addresses, [origin] the address the message came from
  /// (`null` when it came forwarded or collected), [c] code and fixed
  /// neighbours of the pair. Read while the message is being fed —
  /// [feedingCollected] and [Node.feedingUnderCode] cover exactly it — or
  /// while a held-back one is sent ([receiptWays]). [sending]: see
  /// [Target.sending], for step 4.
  Target receiptTarget(Routes? three, CardAddress? origin,
      ({Uint8List code, List<CardAddress> neighbours})? c, Uint8List identifier,
      {Uint8List? sending}) {
    final r = _replay[this];
    if (r?.collected ?? feedingCollected) {
      return Target.outDueTo(three,
          neighbours: c?.neighbours ?? const [], code: c?.code, identifier: identifier,
          sending: sending);
    }
    if (r?.underCode ?? feedingUnderCode) {
      // No identifier: it would start a search call, and the way is known.
      return Target(
          neighbour: c?.neighbours.firstOrNull,
          neighbours: c?.neighbours ?? const [],
          code: c?.code,
          postBoxApplicable: false);
    }
    if (origin != null) return Target(lan: origin, postBoxApplicable: false);
    // Way no longer known (see the file header): steps 1 and 3, no post box.
    return Target.outDueTo(three,
        neighbours: c?.neighbours ?? const [], code: c?.code, postBoxApplicable: false);
  }

  /// The way of the acknowledgement [packet] from [from] to [to]
  /// ([receiptTarget]). One with a display mark that is about to be left in a
  /// post box is owed from here on (§9.2): written while its message is fed,
  /// so the deletion never leaves before the row is on disk. Its deposit id
  /// hangs on the message, not on bytes sealed anew each time: a holder that
  /// holds it acknowledges it and takes no second copy (§8.2).
  Target receiptWay(Uint8List packet, Routes? three, CardAddress? origin,
      ({Uint8List code, List<CardAddress> neighbours})? c, Address to, Address from, bool local) {
    final o = owedReceipt(packet);
    final t = receiptTarget(three, origin, c, to.identifier,
        sending: o == null
            ? null
            : sendingSeed(Uint8List.fromList([...o.identifier, o.withheld ? 1 : 0]), from, to));
    if (o != null && t.stepFour && !local) o.by.owed(o.identifier, o.to, o.withheld);
    return t;
  }

  /// [s] carries [packet]. Only a placing that runs is counted: a step 4 that
  /// left nothing has ended already and tells nobody ([Shipment.placed]).
  void receiptLeaves(Uint8List packet, Address from, Shipment s) {
    final o = owedReceipt(packet);
    if (o == null || !s.target.stepFour || s.placed != null) return;
    final running = _placing[this] ??= {}, key = _owedKey(from, o.to, o.identifier);
    running[key] = (running[key] ?? 0) + 1;
    s.onPlacingEnd = (placed) {
      final n = (running[key] ?? 1) - 1;
      n > 0 ? running[key] = n : running.remove(key);
      if (placed) o.by.placed(o.identifier, o.to);
    };
  }

  /// Sends the owed acknowledgement of [identifier] to [to] again, on the way
  /// of collected post (§9.2) — not while a placing of it still runs. For the
  /// edges of §8.2 only; nothing here repeats by itself.
  void receiptOwedAgain(Messages m, Uint8List identifier, Address to, bool withheld) {
    if ((_placing[this]?[_owedKey(m.me.address, to, identifier)] ?? 0) > 0) return;
    _replay[this] = (collected: true, underCode: false, origin: null);
    try {
      m.receiptSend(identifier, to, null, null, withheld);
    } finally {
      _replay[this] = null;
    }
  }
}
