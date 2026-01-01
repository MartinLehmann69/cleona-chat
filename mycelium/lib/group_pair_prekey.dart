/// One-time prekeys toward group pairs (V4.2 §4.6 "Construction": one stock
/// per contact and per group pair; §4.3 "`s_AB` for co-members who are not
/// contacts"; §16.2.5 "Mixed operation within 4.2"; S447 U-0, package P10).
///
/// ── WHAT A GROUP PAIR GETS ─────────────────────────────────────────────
/// The same as a contact, and nothing of its own: a leg to a co-member
/// (§16.2.2) is an envelope like any other, so it is sealed against a key of
/// a batch the co-member issued, a batch rides on it (`prekey_rider.dart`),
/// and a leg from it consumes a key of the own stock issued to it. The stock
/// is kept per identifier (`prekey_pool.dart`), whichever `s_AB` the pair
/// sends under — a pair that moves to another group's seed (§4.3) keeps it.
///
/// ── WHO HAS SHOWN IT ───────────────────────────────────────────────────
/// As for a contact (`prekey_capability.dart`): the capability notice with
/// bit 32, which the application sends once to every group pair before the
/// first delivery after its content changed (§4.6 "Within 4.2", built in
/// `cleona_service_shared_key.dart` `_capabilityNoticeFirst`), or a batch or
/// a selector envelope from it. A group pair that has not shown it — every
/// co-member on 4.2.8 or 4.2.9 among them — gets form 2 and no batch, byte
/// for byte as before.
///
/// ── WHEN IT ENDS ───────────────────────────────────────────────────────
/// With the last shared group the pair ends, and with it its stock and the
/// batches held of it ([Mailbox.peerEnd] from `mailbox_group_pair.dart`).
library;

import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_group_pair.dart' show MailboxGroupPair;

extension MailboxGroupPairPrekeys on Mailbox {
  /// Whether one-time prekeys may go to [id] (hex) and be taken from it at
  /// all: a contact or a group pair (§4.6 "Construction"). Every other party
  /// stays on form 2 (§4.6 ladder, "toward a party that is not a contact or
  /// group pair").
  bool prekeyPeer(String id) => contactOrNull(id) != null || groupPairOrNull(id) != null;
}
