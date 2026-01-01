/// A mailbox whose identity was wiped on this device (V4.2 §14.4 lock-out,
/// §14.7 Type 17, §21.5.2) — its store is closed for good.
///
/// Deregistering takes such a mailbox off its node, except the LAST one:
/// `Node.deregister` keeps one identity ("a node needs one"), and the
/// mailbox stays until the host is stopped (`serviceDeregister`,
/// `onLastMailboxLeft`). Until then every event of the host still reaches
/// it — a new neighbour, a network change, "application opened", a find,
/// the end of a placing, the checker's turn — and each of them reads the
/// identity's histories and prekeys: the closed store throws, and on the
/// receive path of a search call nobody catches it (S459 L10S-6: exit 255
/// in `smoke_recovery_locked_out_previous`).
///
/// An ended mailbox serves none of them any more: what rests for it is not
/// sent again (§9.3), nothing is entered into its histories, it neither
/// collects its post nor answers a search call in its name (held, D-40) —
/// a deleted identity is "an entry that no longer answers" (§15.8).
library;

import 'package:mycelium/mailbox.dart';
import 'package:mycelium/node_enrolment.dart' show NodeEnrolment;

final Expando<bool> _ended = Expando<bool>('mailbox-ended');

extension MailboxEnded on Mailbox {
  /// Whether this mailbox's identity was wiped on this device.
  bool get ended => _ended[this] ?? false;

  /// Ends this mailbox for good — set by the wipe before it is deregistered
  /// (`serviceDeregister`). A later `Host.register` of the same identity
  /// creates a new [Mailbox] object, which is not ended.
  void end() {
    if (ended) return;
    _ended[this] = true;
    node.postHold(identity, true); // no collection, no answer in its name
  }
}
