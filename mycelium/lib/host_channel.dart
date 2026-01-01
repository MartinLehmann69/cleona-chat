/// Groups and channels on the shared key at the host (V4.2 §16.2.5): the
/// keeper, the author's deposit, the member's collection and the nudge,
/// wired to the node's socket and to the mailboxes.
///
/// Next to the node in an [Expando] (like `host_stream.dart`): `host.dart`
/// and `node.dart` are at their line budget. The kind dispatch hands every
/// packet of `0x60`–`0x6F` here ([HostChannelWire.channelWireUp]), and the
/// collection relay `0x26`/`0x27` of §8.1 ("Collecting through the own fixed
/// neighbour", `channel_relay.dart`).
///
/// Who keeps (§16.2.5 "Keepers"): an always-on desktop installation with
/// evidenced reachability (§11.8a) — the same test as the lane-2 volunteer
/// (`host_stream.dart`, D-31) and the desktop holder of lane 3. S459 E-11:
/// a phone keeps too, while an address family of it is found open from
/// outside (§8.1, §7.3 — the board's proof alone does not do) and it is not
/// in data-saving mode on a metered link — the test of a phone holder of
/// lane 3 (D-30, D-32, `bulk_hold.dart`); a phone that does not keep stays
/// silent to a question and a fetch, so that the member goes on to the next
/// keeper (§16.2.5 step 4).
///
/// A nudge names no identity, only a pair code: it is offered to every
/// mailbox until one opens it, and that mailbox's application gets it
/// ([HostChannel.onNudge]).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/board_node.dart' show NodeAnswer;
import 'package:mycelium/card_address.dart';
import 'package:mycelium/channel_collect.dart';
import 'package:mycelium/channel_count.dart';
import 'package:mycelium/channel_deposit.dart';
import 'package:mycelium/channel_keeper.dart';
import 'package:mycelium/channel_relay.dart';
import 'package:mycelium/device_records.dart';
import 'package:mycelium/host.dart';
import 'package:mycelium/host_media.dart' show bulkFamilyOpen, bulkOwnAddresses;
import 'package:mycelium/node_helpers.dart' show isPrivate, ownTarget;
import 'package:mycelium/node_hop.dart';
import 'package:mycelium/split_flow.dart' show SendEnd;
import 'package:mycelium/host_stream.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_channel.dart';
import 'package:mycelium/node.dart';
import 'package:mycelium/node_outside.dart' show NodeOutside;
import 'package:mycelium/node_silence.dart';
import 'package:mycelium/silence.dart';

final Expando<HostChannel> _channels = Expando<HostChannel>('channel');

/// What the application does with a nudge that a mailbox opened: the
/// sender (identifier hex) and the entry.
typedef NudgeSink = void Function(String fromHex, Uint8List entry);

class HostChannel {
  final Node node;

  /// What this node holds for others survives a restart — set by the host
  /// before the first packet (`Host.start`); without it, in memory.
  DeviceRecords? records;

  /// Where every packet of this file leaves for another node — replaceable
  /// for probes.
  late Object? Function(Uint8List packet, CardAddress to) send = node.rawSend;

  /// S459 E-11: this node is a phone — set by the app seam on the phone
  /// class (`mycelium_seam.dart`), as it sets the lane-3 class.
  bool phone = false;

  /// D-32 for a phone: whether it may hold and hand out now (not in
  /// data-saving mode on a metered link) — set by the app seam.
  bool Function() serveAllowed = () => true;

  /// Whether [InternetAddressType] is found open from outside (open check of
  /// §8.1, or a mapping or pinhole the router granted) — wired from the host
  /// network ([HostChannelWire.channelWireUp]); without one, none is.
  bool Function(InternetAddressType family) familyOpen = (_) => false;

  /// Whether this node keeps; see the library comment. Replaceable for
  /// probes.
  late bool Function() keeps = () {
    final s = HostStream.of(node);
    // S459 E-11 (§16.2.5 "Keepers"): a phone keeps while a family is open.
    final k = phone
        ? (familyOpen(InternetAddressType.IPv4) ||
                familyOpen(InternetAddressType.IPv6)) &&
            serveAllowed()
        : s.volunteer && s.reachable();
    _keepsNoted(k, s);
    return k;
  };

  /// S459 E-11 (§16.2.5 "Keepers", §11.8a): the address this node names for
  /// itself on its own keeper list — its public address when that family is
  /// found open, else a global address of an open family; a phone behind a
  /// translator with open IPv6 names its IPv6.
  CardAddress? ownKeeperAddress() {
    final pub = node.publicAddress;
    InternetAddressType of(CardAddress a) => a.address.length == 4
        ? InternetAddressType.IPv4
        : InternetAddressType.IPv6;
    if (pub != null && familyOpen(of(pub))) return pub;
    for (final a in bulkOwnAddresses(node)) {
      final ip = InternetAddress.fromRawAddress(Uint8List.fromList(a.address));
      if (!isPrivate(ip) && !ip.isLoopback && familyOpen(ip.type)) return a;
    }
    return pub;
  }

  /// Measurement S447 K-1 (no behaviour): the parts of [keeps], written
  /// once at the first evaluation and again whenever they change — at an
  /// evaluation, never on a clock (§1.2). [keepsOpen] is set where
  /// [HostStream.reachable] gets the host's network side (`HostStreamOn`).
  String Function() keepsOpen = () => 'open check not wired';
  String? _keepsLast;
  void _keepsNoted(bool k, HostStream s) {
    final b = node.board;
    final line = 'keeps $k — ${phone ? 'phone, serve allowed ${serveAllowed()}, ' : ''}'
        'volunteer ${s.volunteer}, '
        'reachable ${s.reachable()} (${keepsOpen()}, '
        'board mapping proven ${b?.mappingProven ?? 'no board'}, '
        'board passive proof ${b?.passiveProven ?? 'no board'})';
    if (line == _keepsLast) return;
    _keepsLast = line;
    node.report('channel keeper: $line');
  }

  /// The one way out of keeper, deposit and collection. The owner and the
  /// admins come first on the keeper list (§16.2.5 "Keepers"), so an author
  /// or a member may name its own node: such a packet never reaches the
  /// wire ([ownTarget] — the shell cannot carry it) and goes to [receive]
  /// in the next microtask, with the address it was sent to as the sender,
  /// as on lane 3 (`host_media.dart`). Packets, kinds and answers stay
  /// those of the wire (S407-B19).
  /// A send whose end is not "sent" or "delivered" is reported (S446: an
  /// entry handed out that never arrives must show where it stayed).
  Object? _reported(Object? end, String what, Uint8List p, CardAddress to) {
    if (end is Future<SendEnd>) {
      unawaited(end.then((e) {
        if (e != SendEnd.sent && e != SendEnd.delivered) {
          node.report('channel relay: $what (${p.length} B) to $to — ${e.name}');
        }
      }));
    }
    return end;
  }

  Object? _out(Uint8List p, CardAddress to) {
    if (!ownTarget(node, to)) {
      count.out(p); // S457 measurement: only what reaches the wire
      return p.isNotEmpty && p[0] == kinds.kChannelEntry
          ? _reported(send(p, to), 'keeper hand-out 0x66', p, to)
          : send(p, to);
    }
    scheduleMicrotask(() => receive(
        p, InternetAddress.fromRawAddress(to.address), to.port, false, const []));
    return SendEnd.sent;
  }

  late final ChannelKeeper keeper = ChannelKeeper(
      send: _out,
      allowed: () => keeps(),
      // S459 E-11: a phone that does not keep is silent (§16.2.5 step 4).
      silentWhenNot: () => phone,
      ownAddresses: () => bulkOwnAddresses(node),
      records: records,
      report: node.report);
  /// The deposit asks through the silence building block like every request
  /// (§11.3a), through its own instance. It learns WHICH keeper address was
  /// declared failed — the one the owner's next list leaves out (§16.2.5
  /// "Keepers") — from both: from its own after the repeats of a hold, from
  /// the node's after those of the handshake towards the keeper.
  late final ChannelDepositor depositor = _depositorMade();

  ChannelDepositor _depositorMade() {
    final own = Silence(
        addressesOf: (a, p) => sameNode(node.neighbourhood, a, p, node.speaks),
        failed: node.readiness.addressFailed,
        report: node.report,
        // Its answers stamp at the node's one place (§11.8.4, O-3).
        onAnswered: (a, p) => node.silence.answeredBy(a, p));
    final d = ChannelDepositor(send: _out, silence: own, report: node.report);
    own.onDeclared.add(d.declaredFailed);
    node.silence.onDeclared.add(d.declaredFailed);
    return d;
  }

  /// This node's fixed neighbours (§5.2), through which it collects (§8.1
  /// "Collecting through the own fixed neighbour") — replaceable for probes.
  late List<CardAddress> Function() fixedNeighbours = () => [
        for (final n in node.neighbourhood.fixedNeighbours)
          CardAddress(Uint8List.fromList(n.address.rawAddress), n.port)
      ];

  late final ChannelCollector collector = ChannelCollector(
      send: _out,
      silence: node.silence,
      relays: () => fixedNeighbours(),
      registered: _registeredAt,
      local: (k) => ownTarget(node, k),
      // F-10 a (§16.2.5 step 4): the own keeper store, read without a packet.
      ownStore: (v) => keeper.heldUnder(v),
      report: node.report);

  /// Whether [relay] holds this device's registration (§8.1: it takes a
  /// `0x26` only then) — after the `0x25` of its open round, if one is open
  /// (S448 FE-14: the order by the event, never by a clock).
  Future<bool> _registeredAt(CardAddress relay) {
    final n = node.neighbourhood.recognise(relay);
    final done = Completer<bool>();
    if (n == null) {
      done.complete(false);
    } else {
      node.codeRoute.registration.whenAnswered(n, done.complete);
    }
    return done.future.then((yes) {
      if (!yes) {
        node.report('channel collection: fixed neighbour $relay has not '
            'confirmed this device\'s registration with 0x25 — no 0x26 there '
            '(§8.1, §11.6)');
      }
      return yes;
    });
  }

  /// This node as a hop (`channel_relay.dart`): it relays its devices'
  /// collection (§8.1) and post-box packets (§8.2, `node_hop.dart`).
  late final ChannelRelay relay = ChannelRelay(
      toKeeper: (p, to) {
        count.out(p); // S457 measurement
        return send(p, to);
      },
      toHolder: (p, to) => hopToHolder(node, p, to),
      sameNode: (asked, from) => hopSameNode(node, asked, from),
      arriving: (holder) => hopArriving(node, holder),
      toDevice: (p, to) {
        count.out(p); // S457 measurement
        return _reported(node.rawSend(p, to, foreign: true),
            'relayed answer 0x27', p, to);
      },
      silence: node.silence,
      registered: (a, port) => node.codeRoute.table.deviceAt(a, port) != null,
      isSelf: (k) => ownTarget(node, k) || bulkOwnAddresses(node).any(k.equal),
      speaks: (k) => node.speaks(InternetAddress.fromRawAddress(k.address)),
      answerHere: (inner, device) => inner[0] == kinds.kChannelQuestion
          ? keeper.onQuestion(inner, device)
          : keeper.onFetch(inner, device),
      report: node.report);

  /// The application of each identity, by its mailbox.
  final Expando<NudgeSink> onNudge = Expando<NudgeSink>('nudge');

  /// Nudges opened and handed on — for probes and the statistics (§25).
  int nudgesIn = 0;

  /// S457 measurement: the packets of the shared key at this node
  /// (`channel_count.dart`, beta network only).
  final ChannelCount count = ChannelCount();

  HostChannel._(this.node);

  static HostChannel of(Node node) => _channels[node] ??= HostChannel._(node);

  /// One packet of `0x60`–`0x6F`. [forwarded]: it came over a forwarder or
  /// out of a post box — only a nudge is taken so.
  void receive(Uint8List p, InternetAddress from, int port, bool forwarded,
      List<Mailbox> mailboxes) {
    if (p.isEmpty) return;
    // S457 measurement: what arrived here off the wire (an own packet comes
    // through [_out] and was not counted there).
    if (count.on &&
        !ownTarget(node, CardAddress(Uint8List.fromList(from.rawAddress), port))) {
      count.into(p);
    }
    if (p[0] == kinds.kChannelNudge) {
      for (final m in mailboxes) {
        final opened = m.nudgeOpen(p);
        if (opened == null) continue;
        nudgesIn++;
        onNudge[m]?.call(opened.$1, opened.$2);
        return;
      }
      return; // no pair of this device sends under its code: silence (§11.6)
    }
    if (forwarded) return;
    final at = CardAddress(Uint8List.fromList(from.rawAddress), port);
    switch (p[0]) {
      case kinds.kChannelHold:
        keeper.onHold(p, at);
      case kinds.kChannelQuestion:
        keeper.onQuestion(p, at);
      case kinds.kChannelFetch:
        keeper.onFetch(p, at);
      case kinds.kChannelHeld:
        depositor.onHeld(p);
      case kinds.kChannelSame || kinds.kChannelList || kinds.kChannelEntry ||
            kinds.kChannelEnd:
        // A relayed request's answer goes on to its device (§8.1).
        if (!relay.onAnswer(p, at)) collector.onAnswer(p, at);
      case kinds.kCollectRelay:
        relay.onRelay(p, at);
      case kinds.kRelayedAnswer:
        // §8.2: a holder's answer is the post box's; "relays" and "no
        // answer" carry no identifier and go to both.
        if (node.postBoxDeposit.ways?.onRelayed(p, (from, port)) ?? false) return;
        collector.onRelayed(p, at);
    }
  }
}

extension HostChannelWire on Host {
  /// Called once from `Host._wireUp`. The closure reads [mailboxes] on call.
  void channelWireUp() {
    final c = HostChannel.of(node);
    // R-1 a: what this node shows its registering devices in the `0x25` —
    // read on call, so a probe's replaced [HostChannel.keeps] counts.
    node.keeperCapableFrom(() => c.keeps());
    // S459 E-11: a phone keeps while a family is found open (read on call).
    c.familyOpen = (f) => bulkFamilyOpen(network, f);
    node.groupsReception =
        (p, from, port, forwarded) => c.receive(p, from, port, forwarded, mailboxes);
  }

  HostChannel get channel => HostChannel.of(node);
}
