/// The system channels at the mycelium host (v4_2 §16.0, §16.7; S407 SK-4):
/// the device's [SystemChannelHub] gets the host's transport
/// (`HostDurable.durableAttach`), and the edges of §16.0 reach it here.
///
/// The edges, and ONLY these (SK-1 finding B2):
/// * start — [systemChannelsAttach], called by `hostStart`;
/// * network change — [hostNetworkChanged], run by the one entry
///   `networkChangeEdge` (`mycelium_seam.dart`) every source goes through;
/// * a new neighbour — `Host.onNewNeighbours`, set in `hostStart`;
/// * the user opened a channel — `SystemChannelApi.channelOpened`.
/// A collection the application runs for its own reasons (enrolment,
/// recovery, the app opened) is no edge of this class.
///
/// A desktop holds both channels (25 MB each), a phone none and reads into
/// its 5 MB cache (D-55): the hub's store decides, `!Android && !iOS`.
library;

import 'package:cleona/core/channels/system_channel_hub.dart';
import 'package:cleona/core/moderation/moderation_cover.dart';
import 'package:cleona/core/service/cleona_service.dart';
import 'package:mycelium/durable_attestation.dart' show durableAttestFromCover;
import 'package:mycelium/durable_fetch.dart' show nodeKey;
import 'package:mycelium/durable_id.dart' show kChannelModeration;
import 'package:mycelium/durable_node.dart' show HostDurable;
import 'package:mycelium/host.dart';
import 'package:mycelium/node.dart';
import 'package:mycelium/node_cover.dart' show NodeCover;

final Expando<SystemChannelHub> _hubOfHost = Expando('system-channel-hub');

/// Attaches the device's system channels to [host] — the edge "start".
/// [service] names the device (its device database); every identity on
/// the host shares the hub. The moderation channel rides along
/// ([systemChannelsModerationAttach], S444 K1).
void systemChannelsAttach(Host host, CleonaService service,
    {void Function(String)? report}) {
  if (_hubOfHost[host] != null) return;
  final hub = service.systemChannelHub;
  _hubOfHost[host] = hub;
  hub.isContact = (node) => isContactDevice(host, node);
  final transport = host.durableAttach(hub.stock, phone: hub.store.phone);
  final cover = systemChannelsModerationAttach(host.node, hub,
      profileDir: service.profileDir);
  hub.attach(transport);
  report?.call('mycelium:system channels attached '
      '(holder, ${hub.store.phone ? 'phone' : 'desktop'}'
      '${cover == null ? '' : ', moderation channel with feed-in'})');
}

/// The moderation channel at [node]'s cover stream (v4_2 §5.5 content byte
/// `0x06`, §16.5 "Feed-in" (1), §16.0 "From the cover stream"; S444 K1),
/// after the hub's stock is attached to the transport (`durableAttach`):
///   * [ModerationCover.attach] — whole registrations, votes, reports and
///     consumption objects ride in cover packets the Poisson clock draws
///     anyway; the own ones but a registration, which is deposited (D-212),
///     wait in the device database for their bundle;
///   * `onTakenFromCover` — an object taken from the cover stream and kept
///     gets this holder's attestation in its copy; nothing goes back (§5.5
///     rule 4).
/// The attestations of a deposit (`0x99`) and of a fetch need no wiring
/// here: the hub's stock is the transport's `DurableAttesting`
/// (`system_object_stock.dart`). No packet of its own, no clock, no change
/// of rate (CLAUDE.md rule 5). `null` without a moderation store (a hub of
/// the system-channel probes). A second call returns the first attachment.
ModerationCover? systemChannelsModerationAttach(Node node, SystemChannelHub hub,
    {String? profileDir}) {
  final store = hub.moderation;
  if (store == null) return null;
  final cover = ModerationCover.attach(node.moderationCarry, store,
      db: hub.db, profileDir: profileDir);
  // Whole bytes with a first generation identify no held object: the object
  // itself is named, so the desk learns of a renewal too (§16.0 "Not held":
  // "the missing registration arrives").
  cover.carrier.onTakenFromCover = (whole) => durableAttestFromCover(
      hub.stock,
      kChannelModeration,
      ModerationCover.wholeRead(whole)?.object.bytes ?? whole);
  return cover;
}

/// The edge "network change" for the system channels.
void systemChannelsEdge(Host host) => _hubOfHost[host]?.edge();

/// The edge "a new neighbour" for the system channels: own objects only, no
/// stock question (§16.0 "The stock at an edge", D-205).
void systemChannelsNewNeighbour(Host host) => _hubOfHost[host]?.ownEdge();

/// The network changed: the host reads it anew, then the system channels
/// take the edge — the host part of the one entry `networkChangeEdge`
/// (`mycelium_seam.dart`, S407-LB-P12), its only caller, so the edge cannot
/// be forgotten at one of the sources.
Future<void> hostNetworkChanged(Host host) async {
  await host.networkChanged();
  systemChannelsEdge(host);
}

/// Whether [node] (`address:port`) is a device of a contact of any
/// identity on [host]: where the contact was last seen or what its card
/// names (§16.7: devices of non-contacts first).
bool isContactDevice(Host host, String node) {
  for (final p in host.mailboxes) {
    for (final k in p.contacts) {
      final seen = k.lastSeen;
      if (seen != null && nodeKey(seen) == node) return true;
      for (final a in k.cardsAddresses) {
        if (nodeKey(a) == node) return true;
      }
    }
  }
  return false;
}
