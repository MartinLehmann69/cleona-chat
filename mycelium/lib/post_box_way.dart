/// Which way a post-box packet of this device takes (V4.2 §8.2 "A holder does
/// not learn the sender"): through a hop, as `0x26`, or directly.
///
/// The two asking roles — placing (`post_box_place.dart`) and collecting
/// (`post_box_collect.dart`) — name the way ([BoxWay]); only this file knows
/// who relays, wraps what goes through a hop and unwraps what comes back.
///
/// **A hop is a neighbour that says it relays.** At an edge every neighbour
/// that could be a hop is asked once: a `0x26` with nothing inside. One that
/// was not asked since the last edge is asked when a packet is due. That
/// packet waits for the first answer wait of the question and no longer; a
/// node up to 4.2.10 stays silent, which is no failure (§11.3a) — so the
/// question goes past [Silence] and nothing is repeated.
///
/// No clock outside a running request: the timers here are the answer wait of
/// a question and of a packet that has just left.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/acknowledgement_mark.dart';
import 'package:mycelium/card_address.dart';
import 'package:mycelium/channel_collect.dart' show kRelayWait;
import 'package:mycelium/channel_relay_wire.dart';
import 'package:mycelium/hop_packet.dart' show hopAnswerOf;
import 'package:mycelium/neighbour.dart' as nb;
import 'package:mycelium/post_box_holder.dart' show Neighbour, Send;
import 'package:mycelium/post_box_runs.dart' show neighbourKey;
import 'package:mycelium/silence.dart' show kAnswerWait;
import 'package:mycelium/split_flow.dart' show SendEnd;
import 'package:mycelium/stores_durable.dart';

enum BoxWayKind { foreign, vote, collecting, own }

/// The way of one deposit or one question. Every caller names it; there is no
/// default, so none goes directly by oversight.
class BoxWay {
  final BoxWayKind kind;

  /// The nodes the recipient named and the recipient's own addresses: never a
  /// hop, for they see the recipient (§8.1 "No node may be both hops").
  final List<CardAddress> named, at;

  /// A vote: the devices of a contact or a member, never a hop.
  final bool Function(nb.Neighbour n)? barred;

  /// Why an [BoxWayKind.own] packet goes directly — for the log.
  final String reason;

  /// The holder that gets the packet directly although it is for another
  /// person: the invitation's neighbour at a first contact (§8.1, §8.2).
  final CardAddress? invitation;

  /// A vote: called when it goes to a holder directly — the voter is told.
  final void Function()? onDirect;

  /// Post for another person: through a hop.
  const BoxWay.foreign(
      {this.named = const [], this.at = const [], this.invitation})
      : kind = BoxWayKind.foreign, barred = null, onDirect = null, reason = '';

  /// A vote (§18.4.2): through an open neighbour only.
  const BoxWay.vote(bool Function(nb.Neighbour n) this.barred, {this.onDirect})
      : kind = BoxWayKind.vote, named = const [], at = const [], reason = '',
        invitation = null;

  /// A question for post: directly where this device's codes are registered,
  /// otherwise through one of those nodes.
  const BoxWay.collecting()
      : kind = BoxWayKind.collecting, named = const [], at = const [],
        barred = null, onDirect = null, reason = '', invitation = null;

  /// "Directly, both ways" (§8.2): what the device leaves or collects for its
  /// own identity or publicly.
  const BoxWay.own(this.reason)
      : kind = BoxWayKind.own, named = const [], at = const [], barred = null,
        onDirect = null, invitation = null;
}

/// How a packet handed to a hop ended.
enum HopEnd {
  /// The holder's answer came back.
  answered,

  /// The hop returned a `0x27` without an answer.
  noAnswer,

  /// The hop returned nothing, or its transmission got no end mark.
  silent,
}

/// At most this many (hop, holder) pairs are remembered for an answer.
const int kHandedAtMost = 256;

/// At most this many [PostBoxWay.further] neighbours are asked for one packet;
/// if none of them relays, the next packet asks the next ones.
const int kFurtherAtMost = 4;

class PostBoxWay {
  final Send send;

  /// The neighbours that could be a hop for [way], best first; never one of
  /// [holders].
  final List<Neighbour> Function(BoxWay way, List<Neighbour> holders) possible;

  /// Every other neighbour that could be one: asked only while fewer than two
  /// of [possible] are left, for a packet goes directly only where every
  /// neighbour is named or a holder (§8.2 "Last resort").
  final List<Neighbour> Function(BoxWay way, List<Neighbour> holders) further;

  /// Whether [hop] may get a packet: a fixed neighbour once it acknowledged
  /// the registration (`0x25`) — at the end of a round that is running.
  final Future<bool> Function(Neighbour hop) registered;

  /// Whether [holder] is asked directly by [BoxWayKind.collecting].
  final bool Function(Neighbour holder) codesAt;

  /// Whether [hop] can reach [holder]: one known only under an address of the
  /// own segment is reached only by a hop in it (§8.2 "Last resort").
  final bool Function(Neighbour hop, Neighbour holder) reaches;

  final String Function(Neighbour n) nodeOf;

  /// This device's address as it names it to [hop].
  final CardAddress Function(Neighbour hop) ownAddress;
  final void Function(String)? report;

  /// A holder's answer that came through [hop].
  void Function(Uint8List answer, Neighbour holder, Neighbour hop)? onAnswer;

  /// A hop returned no answer from [holder] — for the collector.
  void Function(Neighbour holder, Neighbour hop)? onNoAnswer;

  PostBoxWay(
      {required this.send,
      required this.possible,
      required this.further,
      required this.registered,
      required this.codesAt,
      required this.reaches,
      required this.nodeOf,
      required this.ownAddress,
      this.report});

  /// By node: asked since the last edge — completes when the node answers or
  /// the answer wait of the question has passed.
  final Map<String, Completer<void>> _asked = {};

  /// The nodes that said they relay, since the last edge.
  final Set<String> _relays = {};

  /// `hop node|holder` → the running packets, oldest pair first. A pair stays
  /// when its packets have ended: a late answer still counts.
  final Map<String, List<Completer<HopEnd>>> _handed = {};
  bool _closed = false;

  /// Whether [n] has said since the last edge that it relays — for probes.
  bool relays(Neighbour n) => _relays.contains(nodeOf(n));

  /// An edge of §8.2: every possible hop is asked anew.
  void edge() {
    _relays.clear();
    final open = [..._asked.values];
    _asked.clear();
    for (final c in open) {
      if (!c.isCompleted) c.complete();
    }
    askNew();
  }

  /// Asks every possible hop not asked since the last edge.
  void askNew() =>
      possible(const BoxWay.foreign(), const []).forEach(_ask);

  void close() {
    _closed = true;
    for (final c in _asked.values) {
      if (!c.isCompleted) c.complete();
    }
    for (final l in [..._handed.values]) {
      for (final c in [...l]) {
        if (!c.isCompleted) c.complete(HopEnd.silent);
      }
    }
  }

  Future<void> _ask(Neighbour hop) {
    if (_closed) return Future.value();
    final node = nodeOf(hop);
    final known = _asked[node];
    if (known != null) return known.future;
    final c = _asked[node] = Completer<void>();
    _out(collectRelayBuild(ownAddress(hop), Uint8List(0)), hop);
    final t = Timer(kAnswerWait, () {
      if (!c.isCompleted) c.complete();
    });
    return c.future.whenComplete(t.cancel);
  }

  /// Sends without waiting; a send that throws has not reached the hop.
  Future<Object?> _out(Uint8List p, Neighbour to) async {
    try {
      final s = send(p, to);
      return s is Future<Object?> ? await s : null;
    } on Object {
      return SendEnd.unreachable;
    }
  }

  /// The hops for a packet of [way] to [holders], best first — those that say
  /// they relay and may be given a packet. Empty: it goes directly.
  Future<List<Neighbour>> hops(BoxWay way, List<Neighbour> holders) async {
    if (way.kind == BoxWayKind.own || _closed) return const [];
    final all = [...possible(way, holders)];
    if (all.where(_mayRelay).length < 2) {
      final there = all.map(nodeOf).toSet();
      all.addAll(further(way, holders)
          .where((h) => _mayRelay(h) && there.add(nodeOf(h)))
          .take(kFurtherAtMost));
    }
    await Future.wait(all.map(_ask));
    final out = <Neighbour>[];
    for (final h in all) {
      if (_relays.contains(nodeOf(h)) && await registered(h)) out.add(h);
    }
    return out;
  }

  /// Says it relays, or has not been asked to the end since the last edge.
  bool _mayRelay(Neighbour h) {
    final node = nodeOf(h);
    return _relays.contains(node) || !(_asked[node]?.isCompleted ?? false);
  }

  /// Whether [way] itself says that [holder] is reached directly.
  bool directBy(BoxWay way, Neighbour holder) {
    final i = way.invitation;
    return way.kind == BoxWayKind.own ||
        i != null && nodeOf((_ip(i), i.port)) == nodeOf(holder);
  }

  /// §8.2 "Collecting": whether a question of [way] goes to [holder] directly.
  bool asksDirectly(BoxWay way, Neighbour holder) =>
      way.kind == BoxWayKind.own || codesAt(holder);

  /// The next hop for a question to [holder] not in [tried] (nodes; it is
  /// added there), `null`: none is left, it goes directly.
  Future<Neighbour?> nextHop(
      BoxWay way, Neighbour holder, Set<String> tried) async {
    for (final h in await hops(way, [holder])) {
      if (!reaches(h, holder) || !tried.add(nodeOf(h))) continue;
      report?.call('box way: question to ${neighbourKey(holder)} via '
          '${neighbourKey(h)} (0x26)');
      return h;
    }
    report?.call('box way: LAST RESORT question to ${neighbourKey(holder)} '
        'directly — no hop reaches it; it sees both ends (§8.2)');
    return null;
  }

  static String _pair(String hopNode, Neighbour holder) =>
      '$hopNode|${neighbourKey(holder)}';

  /// Remembers that [hop] was handed a packet for [holder].
  List<Completer<HopEnd>> _hand(Neighbour hop, Neighbour holder) {
    final k = _pair(nodeOf(hop), holder);
    final l = _handed.remove(k) ?? [];
    _handed[k] = l; // newest last
    if (_handed.length > kHandedAtMost) {
      final idle = _handed.keys.where((x) => _handed[x]!.isEmpty).firstOrNull;
      if (idle != null && idle != k) _handed.remove(idle);
    }
    return l;
  }

  /// Hands [p] for [holder] to [hop] and says how it ended. [answered]
  /// completes when the station has its answer.
  Future<HopEnd> through(
      Neighbour hop, Neighbour holder, Uint8List p, Future<void> answered) {
    final running = _hand(hop, holder);
    final c = Completer<HopEnd>();
    void end(HopEnd e) {
      if (!c.isCompleted) c.complete(e);
    }

    running.add(c);
    final t = Timer(kRelayWait, () => end(HopEnd.silent));
    unawaited(answered.then((_) => end(HopEnd.answered)));
    unawaited(hand(hop, holder, p).then((left) {
      if (!left) end(HopEnd.silent);
    }));
    return c.future.then((e) {
      t.cancel();
      running.remove(c);
      if (e == HopEnd.silent && !_closed) silentHop(hop);
      return e;
    });
  }

  /// Hands [p] for [holder] to [hop]; `false`: its transmission got no end
  /// mark, or the hop is unreachable.
  Future<bool> hand(Neighbour hop, Neighbour holder, Uint8List p) async {
    if (p.isNotEmpty && kPromisesStorage.contains(p[0])) {
      // Inside a `0x26` the delete receipt passes the splitter's gate unseen.
      try {
        await storesDurable?.call();
      } on Object catch (e) {
        report?.call('stores not durable, promise not sent: $e');
        return true; // no failure of the hop
      }
    }
    if (_closed) return true;
    _hand(hop, holder);
    final outer = acknowledgementCarry(p, collectRelayBuild(_card(holder), p));
    final end = await _out(outer, hop);
    return end != SendEnd.unconfirmed &&
        end != SendEnd.unreachable &&
        end != SendEnd.refused;
  }

  /// [hop] returned nothing: it is no hop any more until the next edge.
  void silentHop(Neighbour hop) {
    if (!_relays.remove(nodeOf(hop))) return;
    report?.call('box way: ${neighbourKey(hop)} took a packet and returned '
        'nothing — no hop before the next edge (§8.2)');
  }

  /// A `0x27` from [from]. `true`: it belonged to the post box alone.
  bool onRelayed(Uint8List packet, Neighbour from) {
    final r = relayedAnswerRead(packet);
    if (r == null || _closed) return false;
    // A keeper's answer (§8.1) is the channel collector's, also where this
    // hop was handed a post-box packet for the same node (§8.2).
    if (r.inner.isNotEmpty && hopAnswerOf(r.inner) == null) return false;
    final node = nodeOf(from);
    final asked = _asked[node];
    final holder = (_ip(r.keeper), r.keeper.port);
    final running = _handed[_pair(node, holder)];
    if (asked != null && r.inner.isEmpty && running == null) {
      if (_relays.add(node)) {
        report?.call('box way: ${neighbourKey(from)} relays');
      }
      if (!asked.isCompleted) asked.complete();
      return false; // nothing inside: also the channel collector's to read
    }
    if (running == null) return false; // nothing was handed to it for this node
    if (r.inner.isNotEmpty) {
      onAnswer?.call(r.inner, holder, from);
      return true;
    }
    report?.call('box way: ${neighbourKey(from)} reports no answer from '
        '${neighbourKey(holder)}');
    for (final c in [...running]) {
      if (!c.isCompleted) c.complete(HopEnd.noAnswer);
    }
    onNoAnswer?.call(holder, from);
    return false;
  }

  static CardAddress _card(Neighbour n) =>
      CardAddress(Uint8List.fromList(n.$1.rawAddress), n.$2);
  static InternetAddress _ip(CardAddress c) =>
      InternetAddress.fromRawAddress(c.address);
}
