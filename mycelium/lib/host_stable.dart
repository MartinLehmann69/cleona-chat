/// The stable nodes at the host (S457 E-17: B-F1 a, B-F2 a, B-F3 a, B-F4 b) —
/// where the four stages of `berichte/S457-VORLAGE-443-NOSTR.md` part B meet
/// the host: the persistent first-confirmation stamps (`standing_store.dart`),
/// the stable nodes read from invitation lines as source 3 (§11.8.3, stage 1),
/// the own record at up to three stable neighbours (stage 2a), the slice
/// directory before the relays (stage 2b), and the relays read only when no
/// neighbour answers (stage 3, `host_outside.dart` [outsideReadWanted]).
///
/// Publishing stays as §11.9 has it (B-F3 a): every node with a reachable
/// address writes its record to the relays; the switch of source 4 (§11.9,
/// §23.9.2) turns off the stable records and the slices as well — a node
/// that withdrew from what newcomers can find does not appear in a
/// directory either.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mycelium/board_node.dart' show NodeAnswer;
import 'package:mycelium/card.dart' show Card, CardAddress;
import 'package:mycelium/card_stable.dart';
import 'package:mycelium/device_records.dart' show DeviceRecords;
import 'package:mycelium/host.dart';
import 'package:mycelium/host_memory.dart' show HostMemory;
import 'package:mycelium/host_outside.dart' show OutsideSource;
import 'package:mycelium/neighbour_found_by.dart' show NeighbourSource;
import 'package:mycelium/neighbourhood.dart';
import 'package:mycelium/node_first_contact_box.dart' show NodeFirstContactBox;
import 'package:mycelium/stable_node.dart';
import 'package:mycelium/stable_record_node.dart';
import 'package:mycelium/standing_store.dart';

final Expando<StandingStore> _standing = Expando('standing');

/// Opens the stamps and lays them onto the remembered neighbours of [memory]
/// — BEFORE the host network takes them over (source 1, §11.8.3).
StandingStore standingOpen(DeviceRecords records, HostMemory memory,
    void Function(String)? report) {
  final s = StandingStore(records, report: report);
  final l = memory.rememberedNeighbours;
  l.setAll(0, s.apply(l));
  return s;
}

/// Wires stages 1–3 into [w] once its network stands.
void stableWireUp(Host w, OutsideSource outside, StandingStore standing) {
  _standing[w] = standing;
  final n = w.node.neighbourhood;
  w.network.onSaved = standing.save;
  w.network.hints.invitationAddresses = () => [ // §11.8.3 source 3
        for (final p in w.mailboxes)
          for (final k in p.contacts) ...[...k.cardsAddresses, ...k.neighbours],
        for (final s in standing.fromCards) s.address, // stage 1
      ];
  final r = StableRecords.attach(w.node)
    ..holding = () => w.node.board?.reachableProven ?? false;
  // §8.2 (S467 F-19 a): the stable nodes its lines name are meeting points
  // too — the issuer asks them under its invitation values at each edge.
  w.node.meetingStable = () => [for (final s in stableForLine(w)) s.address];
  outside.onRecord = (event) async {
    final holders = [
      for (final s in stableNeighbours(n, DateTime.now(), strangers: false))
        s.address
    ];
    if (holders.isNotEmpty) await r.deposit(event, holders);
  };
  outside.sliceRound = () async {
    final at = <CardAddress>[
      for (final s in standing.fromCards)
        if (s.holds) s.address,
      for (final x in n.all)
        if (r.showed(x.sendAddress)) x.sendAddress,
    ];
    final entries = await r.sliceRound(at);
    if (entries.isNotEmpty) {
      w.network.hints
          .candidates(entries, source: NeighbourSource.externalRecords);
    }
  };
}

/// The stable nodes for a line this host issues NOW (stage 1): up to three,
/// each with its "holds" bit — set where it showed this node the kinds of
/// stage 2a.
List<StableNode> stableForLine(Host w) {
  final r = StableRecords.of(w.node);
  return [
    for (final s in stableNeighbours(w.node.neighbourhood, DateTime.now(),
        named: [ // F-20 a: a young device passes on the stable nodes it was given
          for (final s in _standing[w]?.fromCards ?? const <StableNode>[])
            s.address
        ]))
      (address: s.address, holds: r?.showed(s.address) ?? false)
  ];
}

/// Holders to ask for a record key before the relays (stage 2a): the stable
/// nodes of read lines with their "holds" bit, then [near].
List<CardAddress> stableHoldersNear(Host w, [List<CardAddress> near = const []]) => [
      ...near,
      for (final s in _standing[w]?.fromCards ?? const <StableNode>[])
        if (s.holds) s.address,
    ];

extension HostStable on Host {
  /// The stable nodes [k]'s line names, kept while a join of it is open: the
  /// answer may lie there (§8.2), and the stored card does not carry them.
  void stableLineRemember(Card k) => _standing[this]
      ?.lineAdmit(k.code, k.expiryUnixSeconds, cardStableNodes(k));

  void stableLineForget(Card k) => _standing[this]?.lineForget(k.code);

  /// [k], read back from storage, naming its line's stable nodes again.
  Card stableLineRestore(Card k) =>
      cardShowingStable(k, _standing[this]?.lineNodes(k.code) ?? const []);

  /// A read line named [nodes] (stage 1): kept restart-proof as source 3,
  /// entered as hints, and each one's board asked once (§11.8a) — the
  /// reader fills up from it instead of from the relays.
  void stableRemember(List<StableNode> nodes) {
    if (nodes.isEmpty) return;
    _standing[this]?.admit(nodes);
    for (final s in nodes) {
      neighbourRemember(s.address.address, s.address.port);
      final b = node.board;
      if (b == null) continue;
      unawaited(b
          .ask(Neighbour(
              InternetAddress.fromRawAddress(Uint8List.fromList(s.address.address)),
              s.address.port,
              kUnconfirmed))
          .then((_) {}, onError: (Object e) => report?.call('Board of $s: $e')));
    }
    report?.call('Invitation: ${nodes.length} stable node(s) read — '
        'source 3, boards asked');
  }
}
