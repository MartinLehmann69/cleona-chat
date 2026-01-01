/// The one address question to a second address of a node (V4.2 §11.8.7,
/// owner 19.12.2026 "f7a", S469 K-5; D-218).
///
/// "It is asked one address question (§11.8.6) under that link — under the
/// newer one where both hold a link —, once per address and link, and a
/// packet from that address that opens under that link puts the link under
/// both." When it goes out before a packet, and what waits for its answer,
/// is decided in `shell_asked.dart`; here is the question itself, and the
/// join of two addresses that hold a link each.
///
/// WHY. A node handshakes with a second address before it can know whose it
/// is. The counterpart knows both addresses of THIS node and moves both to
/// the new key; this node moved one, and what it sent over the other was
/// unreadable there (19.12.2026 15:14:46, two nodes).
///
/// **The list alone moves nothing.** Who belongs together is an unsigned
/// claim: a neighbour could name a stranger's address as its own. So the
/// question goes out under the newer link while the address keeps its own
/// (`Shell.askOlder`). Only who holds that link can read it, and any packet
/// that comes back from the address under it is the proof (`roamReceive`).
///
/// **Once, not repeated, and silence says nothing.** It goes to an address
/// whose path stands already, as "who are you" does on a proven path (D-87).
/// A stranger wrongly named gets ONE packet it cannot read, which a shell
/// leaves unanswered (§11.8.7); a repeat would make two, and it would start a
/// handshake — a second key after all. No address fails by its silence. Lost,
/// it leaves two links, as before. Its answer `0x41` finds no waiting request
/// in `outside_route.dart` and is dropped there: the proof is the packet.
///
/// When: at the join — a pair of addresses that stands in one neighbour and
/// did not before —, and when the shell asks ([Shell.asked]).
library;

import 'dart:io' show InternetAddress;
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/neighbour.dart' show Neighbour;
import 'package:mycelium/node.dart';
import 'package:mycelium/outside_route.dart' show kIdentifierLength;
import 'package:mycelium/shell.dart';

/// Asks at every join in [k]'s neighbour list, through [shell], and gives
/// [shell] the question it asks itself. Once per node.
void oneLinkAtJoin(Node k, Shell shell) {
  void ask(InternetAddress a, int p, String why) {
    k.report('One link: ${a.address}:$p asked $why (§11.8.7)');
    k.outsideRoute.send(
        (BytesBuilder()
              ..addByte(kinds.kWhatIsMyAddress)
              ..add(SodiumFFI().randomBytes(kIdentifierLength)))
            .toBytes(),
        a,
        p);
  }

  shell.asked.ask = (a, p) => ask(a, p, 'under the link of its node before it is used');

  // The pairs of addresses that stand in one neighbour; bounded by the list
  // (32 neighbours, 4 addresses each): a pair leaves with its address.
  final joined = <(String, String)>{};

  /// Whether a pair of [n] is new; takes all of them.
  bool takes(Neighbour n) {
    var fresh = false;
    for (final a in n.addresses) {
      for (final b in n.addresses) {
        if (a.key.compareTo(b.key) < 0 && joined.add((a.key, b.key))) fresh = true;
      }
    }
    return fresh;
  }

  k.neighbourhood.observe(
    removed: (gone) {
      for (final a in gone.addresses) {
        joined.removeWhere((p) => p.$1 == a.key || p.$2 == a.key);
      }
    },
    onConfirmed: (_) {},
    joined: () {
      for (final n in k.neighbourhood.all) {
        if (!takes(n)) continue;
        shell.askOlder([for (final a in n.addresses) (a.address, a.port)],
            (a, p) => ask(a, p, 'under the newer link of its node'));
      }
    },
  );
}
