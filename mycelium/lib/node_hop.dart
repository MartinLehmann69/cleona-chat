/// A node as a hop (V4.2 §8.1, §8.2): where the packets `0x26`/`0x27` and the
/// answers of a holder branch off, and the hop's way to a holder.
///
/// There is one relaying table per node (`channel_relay.dart`), held by
/// `host_channel.dart`; every node relays, also one without a host.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart';
import 'package:mycelium/host_channel.dart';
import 'package:mycelium/node.dart';
import 'package:mycelium/node_helpers.dart' show ownTarget;
import 'package:mycelium/split_flow.dart' show SendEnd;

/// A `0x26` or `0x27` at [k]. The host's reception takes it where there is
/// one (`HostChannelWire.channelWireUp`), otherwise the node itself.
void hopReceive(Node k, Uint8List p, InternetAddress from, int port, bool forwarded) {
  final host = k.groupsReception;
  if (host != null) return host(p, from, port, forwarded);
  HostChannel.of(k).receive(p, from, port, forwarded, const []);
}

/// A post-box packet at [k]: a holder's answer to a packet this node relayed
/// goes to its device; everything else is the own post box's.
void boxReceive(Node k, Uint8List p, InternetAddress from, int port) {
  final at = CardAddress(Uint8List.fromList(from.rawAddress), port);
  if (HostChannel.of(k).relay.onBoxAnswer(p, at)) return;
  k.postBoxDeposit.receive(p, from, port);
}

/// A relayed post-box packet to [holder] — others' transmission (§20.2). To
/// this node itself it never reaches the wire, as in `postBoxSend`
/// (`node_split.dart`); the answer comes back through [boxReceive].
Future<SendEnd> hopToHolder(Node k, Uint8List p, CardAddress holder) {
  if (ownTarget(k, holder)) {
    final a = InternetAddress.fromRawAddress(holder.address);
    scheduleMicrotask(() => boxReceive(k, p, a, holder.port));
    return Future.value(SendEnd.sent);
  }
  return k.rawSend(p, holder, foreign: true);
}

/// Whether [from] is the node asked at [asked] (§11.8.4): the same address
/// or another under the same link.
bool hopSameNode(Node k, CardAddress asked, CardAddress from) =>
    asked.equal(from) ||
    (k.postBoxDeposit.sameCounterpart?.call(
            InternetAddress.fromRawAddress(asked.address), asked.port,
            InternetAddress.fromRawAddress(from.address), from.port) ??
        false);

/// Whether parts of a transmission from [holder] are arriving at [k] now.
bool hopArriving(Node k, CardAddress holder) =>
    k.postBoxDeposit.arriving?.call(
        (InternetAddress.fromRawAddress(holder.address), holder.port)) ??
    false;
