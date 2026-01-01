/// A group pair heard under a group by the CODE a signed envelope came under
/// (V4.2 §4.3 "A side moves its sending to a new shared group with a smaller
/// identifier only once a packet from the other side under that group's
/// `s_AB` shows that the other side carries it", §4.4.3, §8.1; S431 D-131;
/// S449 F-L6GP1 a).
///
/// A tagged envelope names its group by the `K_AB` its tag held under
/// (`mailbox_envelope_tag.dart`, [MailboxGroupPair.groupPairHeard]). The
/// SIGNED form names none — a 4.2.8 device sends only that form, and a newer
/// one sends it until the pair has shown it reads the tagged form. Such a
/// packet still came under a code, and a code hangs on exactly one seed: the
/// code of direction co-member → this identity on a UTC day, formed from the
/// `K_AB` of that group's `s_AB` (`pair.dart`, [pairCode]). The code is the
/// one the forwarder delivered the content under ([Forwarder.arriving],
/// `forward.dart`), read while the envelope is being opened — the feed is
/// synchronous (`node_codes.dart`, [Node.feed]).
///
/// ── ONLY AFTER THE CHECK ────────────────────────────────────────────────
///
/// The code alone proves nothing: a fixed neighbour holds every registered
/// code and could put any content under it. So this is called by the
/// envelope only once BOTH signatures of the signed form held and the sender
/// was accepted (`envelope.dart`, [EnvelopeSignedHeld]); the sender must be
/// the group pair itself. Nothing on the wire or in the store changes.
library;

import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_group_pair.dart';
import 'package:mycelium/mailbox_pair_renewal.dart' show MailboxPairRenewal;
import 'package:mycelium/pair.dart' show foundingPk, pairCode, utcDay;

extension MailboxGroupPairHeard on Mailbox {
  /// A signed envelope from [from] held. Came it under an own code that is
  /// the code of a group the pair carries and has not been heard under yet,
  /// the pair has been heard under that group ([groupPairHeard]). Yesterday,
  /// today and tomorrow, as the inbound codes ([CodeRoute.isOwnCode]).
  void groupPairSignedHeld(Address from, {DateTime? now}) {
    final code = node.forwarder.arriving;
    if (code == null) return;
    final id = identifierFrom(from);
    final p = groupPairOrNull(id);
    if (p == null || p.address.foundingEd25519Pk == null) return;
    final today = utcDay(now ?? DateTime.now());
    final me = foundingPk(identity.postBox.address);
    for (final e in p.groupSeeds.entries) {
      if (p.heard.contains(e.key)) continue;
      final kAB = pairKey(p.address, e.value);
      for (var day = today - 1; day <= today + 1; day++) {
        final c = pairCode(kAB, fromPk: foundingPk(p.address), toPk: me, day: day);
        if (!_same(c, code)) continue;
        report?.call('group pair ${id.substring(0, 8)}: signed envelope under '
            'the code of group ${e.key.substring(0, 8)} (D-131)');
        groupPairHeard(id, kAB);
        return;
      }
    }
  }
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
