/// The cover stream at the node — network kind and start (S391, §5.1, §5.3; W1, W3).
///
/// Its own file, because `node.dart` is at the line budget. Here is HOW
/// the node learns whether its network is metered; the cover stream itself
/// (`cover_stream.dart`) asks nobody, it gets the value set.
///
/// **The question is asked by the app, not by mycelium.** Whether a connection is metered
/// is known by the operating system (W1), and the routes there (plugin,
/// method channel, `nmcli`, PowerShell) belong to the app
/// (`lib/core/util/network_metered.dart`). The seam sets [networkKindRead];
/// without it the stream stays at the W/LAN mean.
///
/// **Read only at edges**: at start ([coverAttach]) and at
/// every network change (`Node.networkEnvironmentNewRead`). No clock, no packet.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/card_address.dart' show CardAddress;
import 'package:mycelium/cover_moderation.dart';
import 'package:mycelium/durable_channel_capability.dart';
import 'package:mycelium/durable_fetch.dart' show nodeKey;
import 'package:mycelium/durable_id.dart' show kChannelModeration;
import 'package:mycelium/durable_node.dart' show DurableNode;
import 'package:mycelium/node.dart';

final Expando<Future<bool> Function()> _networkKind =
    Expando<Future<bool> Function()>('netzartLesen');

final Expando<CoverModeration> _moderation =
    Expando<CoverModeration>('coverModeration');

extension NodeCover on Node {
  /// Who reads the network kind — `true` means metered.
  set networkKindRead(Future<bool> Function()? read) => _networkKind[this] = read;

  /// Reads the network kind and sets it at the cover stream. An error while reading
  /// leaves the last value standing: the rate is an accessory, no reason to let a
  /// network edge fail.
  Future<void> networkKindNewRead() async {
    final read = _networkKind[this];
    if (read == null) return;
    try {
      coverStream.metered = await read();
    } on Object catch (e) {
      report('Cover stream: network type not readable ($e) — rate stays');
    }
  }

  /// Sets the reader and reads once — the edge „start" for the network kind.
  /// The stream itself is already running by then (`Node.start`).
  void coverAttach(Future<bool> Function() read) {
    networkKindRead = read;
    unawaited(networkKindNewRead());
  }

  /// Whole moderation objects in this node's cover stream (§5.5 `0x06`,
  /// §16.5 "Feed-in", `cover_moderation.dart`) — attached once by the
  /// application; a second call returns the first carrier.
  CoverModeration moderationCarry({
    required List<WholeObject> Function() carried,
    required bool Function(Uint8List object) take,
    required void Function(Uint8List object) release,
    required Duration longestWait,
  }) =>
      _moderation[this] ??= (CoverModeration(coverStream,
          carried: carried,
          take: take,
          release: release,
          longestWait: longestWait)
        ..report = report
        ..capable = ((t) => _moderationCapable(this, t))
        ..attach());

  /// The attached carrier, or `null`.
  CoverModeration? get moderationCarrier => _moderation[this];
}

/// D-206 (§16.5 "Feed-in" (1)): whether the drawn cover target has shown the
/// moderation channel (§16.0 "Older 4.2 versions") — under any address of
/// the same open neighbour, because it may have shown it from another
/// address than the one the stream draws (§11.8). Without the system
/// channels' transport at the node no target has shown it.
bool _moderationCapable(Node node, (InternetAddress, int) target) {
  final d = DurableNode.of(node);
  if (d == null) return false;
  final k = nodeKey(CardAddress(Uint8List.fromList(target.$1.rawAddress), target.$2));
  for (final n in node.neighbourhood.openSet()) {
    final keys = [for (final a in n.addresses) nodeKey(a.asCardAddress)];
    if (keys.contains(k)) {
      return keys.any((x) => d.isCapableFor(kChannelModeration, x));
    }
  }
  return d.isCapableFor(kChannelModeration, k);
}
