/// The ONE address a device speaks to a neighbour under (V4.2 §8.1, §11.8.9;
/// S448 FE-P2-3).
///
/// A neighbour recognises a registered device only by the address a packet
/// came from, and keeps ONE entry per device and address family. A device
/// that holds the neighbour under two addresses of one family therefore must
/// not send the registration `0x24`, the keep-alive and the open check
/// `0x48` to different ones: the operating system picks the source address
/// per destination, and the neighbour would move its entry on every change
/// (one `0x40` each) or drop the `0x48` as not registered.
///
/// The address is the one that answered the last `0x25` of this network. It
/// holds as long as the neighbour still has it; a failed address is gone from
/// the neighbour ([Neighbourhood.useFailed], §11.3a), and a network change
/// forgets it — then, and in a family without a `0x25`, the choice is the
/// most recently confirmed address ([Neighbour.confirmedIn]).
///
/// While a registration still waits for its `0x25`, it is the address that
/// `0x24` went to: the neighbour has its entry there on arrival, before the
/// answer is back. Another address of the neighbour confirmed in between
/// stands first in its list, and a keep-alive to that one moved the entry
/// away from where the `0x25` and then the `0x48` went (S469 RCA25-1).
library;

import 'dart:io';

import 'package:mycelium/neighbour.dart';

class SpokenAddress {
  /// By [Neighbour.id]: the address that answered the last `0x25`.
  final Map<int, (InternetAddress, int)> _by = {};

  /// By [Neighbour.id]: the address the registration under way went to last.
  final Map<int, (InternetAddress, int)> _asked = {};

  /// A `0x24` to neighbour [id] goes out to [address]:[port].
  void asked(int id, InternetAddress address, int port) =>
      _asked[id] = (address, port);

  /// [address]:[port] of neighbour [id] answered a `0x25`.
  void answered(int id, InternetAddress address, int port) =>
      _by[id] = (address, port);

  /// The registration of neighbour [id] has ended, answered or silent.
  void ended(int id) => _asked.remove(id);

  /// The network changed: the next `0x25` names the address anew.
  void forget() {
    _by.clear();
    _asked.clear();
  }

  /// The address of [n] in family [t], confirmed not before [notBefore], that
  /// this device speaks to — the one a registration under way went to, else
  /// the answered one, while [n] still holds it.
  NeighbourAddress? of(Neighbour n, InternetAddressType t, DateTime notBefore) {
    for (final w in [_asked[n.id], _by[n.id]]) {
      if (w == null || w.$1.type != t) continue;
      for (final a in n.addresses) {
        if (a.isAt(w.$1, w.$2) && !a.last.isBefore(notBefore)) return a;
      }
    }
    return n.confirmedIn(t, notBefore);
  }

  /// The address of [n] a registration goes to among [candidates] (the ones
  /// this node speaks): the answered one while it is among them.
  NeighbourAddress? registrationTarget(
      Neighbour n, Iterable<NeighbourAddress> candidates) {
    final w = _by[n.id];
    if (w != null) {
      for (final a in candidates) {
        if (a.isAt(w.$1, w.$2)) return a;
      }
    }
    return candidates.firstOrNull;
  }
}
