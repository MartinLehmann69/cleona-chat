/// Step 3 once the recipient's code arrives (V4.2 §8.1 "Sender behaviour";
/// S459 GJC-1, `berichte/S459-RCA-LEGS-Z8-GJC.md` case 2; built S462,
/// `berichte/S462-BAU-GJC1.md`).
///
/// §8.1: "A sender that is itself one of the recipient's named fixed
/// neighbours holds the recipient's codes and hands the `0x20` to the
/// recipient's device directly, as forwarder step 2 does." The rule assumes
/// the codes are here. At the edge "new group pair" (§8.2) both members form
/// the pair within milliseconds and send their day keys at once; each names
/// the other as its only fixed neighbour, and neither has registered the
/// pair's codes at the other yet. Step 3 then leaves nothing
/// (`code_send.dart` [heldHereFirst]: own address left out, no `0x22`),
/// step 4 leaves nothing (no day key of the counterpart yet), and no further
/// event sent the notice before the next edge — measured in
/// `smoke_group_join_concurrent_run`: the registration arrived 0.5 s later,
/// and both notices stayed lost.
///
/// The arrival of the recipient's `0x24` is the moment the assumption of §8.1
/// becomes true. The sending whose step 3 left no packet is then handed to
/// its mailbox, which sends it again under its identifier the way an edge
/// does (§9.3) — SEALED ANEW from its content with the state of now, never
/// the packet sealed before (S459: sending that old packet again carried a
/// tag or a seed the sender no longer used, and `smoke_group_pair` went red;
/// reverted in `9b1c567ff`). Once per sending, at this event, no clock (§5.4,
/// working rule 5). Nothing for a sending that is acknowledged or whose step 3
/// did send a packet.
///
/// S466 T-76P3-1 (owner S466 E-6 "f1 b"; §9.3 exception for this event): a
/// sending whose post box copy is still being placed or already placed goes
/// too — but on steps 1 and 3 only, its copy with the holders stands (no
/// second placing); the caller decides by `placed` (`host_codes.dart`).
/// Measured in the door lab: a contact accepted behind a door got the
/// acceptor's first messages under a pair code it registered 0.8 s later;
/// both were placed 0.6 s and 1.8 s after its `0x24`, and nothing reached it
/// before its next edge (`berichte/S466-RCA-TUER-76P3.md`).
library;

import 'dart:typed_data';

import 'package:mycelium/address.dart';
import 'package:mycelium/card_address.dart';
import 'package:mycelium/ladder.dart' show LadderStep, Shipment;
import 'package:mycelium/node_helpers.dart' show hexFrom, shortFrom;

/// An open sending of this node under a code (`node_codes.dart`).
typedef OpenSending = ({Shipment s, Address to, Address from});

/// The sendings already handed back — each at most once (S462 GJC-1). Weak:
/// a sending that ends and is forgotten takes its mark with it.
final Expando<bool> _handedBack = Expando<bool>('S462 GJC-1 handed back');

/// Marks [s] as handed back; `false` if it was already — each sending goes
/// again at most once, whether the recipient's `0x24` or the answer to a
/// `0x23` of `code_send_not_held.dart` comes first (S466 E-13, D-192).
bool handBackOnce(Shipment s) {
  if (_handedBack[s] == true) return false;
  _handedBack[s] = true;
  return true;
}

/// For every code of an arriving registration ([codes]): each open sending in
/// [open] under it whose step 3 left no packet although its recipient named
/// this node ([self]). Each is returned once and never again; the caller hands it
/// to its mailbox AFTER this returns ([open] changes when it sends again).
List<OpenSending> heldNowDue(List<Uint8List> codes,
    Map<String, List<OpenSending>> open,
    {required bool Function(CardAddress a) self,
    void Function(String)? report}) {
  final due = <OpenSending>[];
  for (final code in codes) {
    for (final e in open[hexFrom(code)] ?? const <OpenSending>[]) {
      final s = e.s;
      if (s.finished) continue; // §9.2
      if (s.started.contains(LadderStep.neighbour)) continue; // a packet left
      final t = s.target;
      final named = t.neighbours.isEmpty
          ? [if (t.neighbour case final n?) n]
          : t.neighbours;
      if (!named.any(self)) continue; // not the case of §8.1 "itself named"
      if (!handBackOnce(s)) continue;
      due.add(e);
      report?.call('Step 3: code ${shortFrom(hexFrom(code))} registered here '
          'now — its step 3 had left no packet although the recipient named '
          'this node; sent again, sealed anew'
          '${s.placed != false ? ' on steps 1 and 3 only, its post box copy stands' : ''}'
          ' (§8.1, §9.3, S462 GJC-1, S466 T-76P3-1)');
    }
  }
  return due;
}
