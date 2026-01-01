/// A placed message goes once more when the recipient shows itself on the
/// direct way (V4.2 §9.3 "A placed message that is not collected"; owner
/// S469 E-37 "f9a", wording N-1 of `berichte/S470-VORLAGE-NORM.md`; finding
/// RCA26-2, `berichte/S469-RCA26-MEDIEN.md`; built S470,
/// `berichte/S470-BAU-F9.md`).
///
/// Placed is final at an edge (§9.3): the copy lies with the holders, and the
/// recipient collects it. Measured in `smoke_media_lane2_run`: the holders A
/// chose and the nodes B asked had no living node in common, and the
/// announcement never arrived — although A's next message to B was
/// acknowledged straight from B's address 1.6 s after it left.
///
/// That acknowledgement is the event: when an acknowledgement of the
/// recipient arrives on step 1 or 3 rather than from a post box, each placed
/// message to it that is not acknowledged goes once more on steps 1 and 3,
/// sealed anew under the same identifier, without a second placing — the way
/// of D-192 and D-194 ([MailboxOutbound.sendStepThreeHeldNow]). Once per
/// message: the mark [handBackOnce] is the one of D-192 and D-194, so the
/// three together send a message again at most once. An event, no clock
/// (§5.4, working rule 5).
///
/// How the way is known — read while the receipt is fed, which is
/// synchronous from the wire to [MailboxInbound.receiptArrived]:
///  * step 1: [Outbound.acknowledgedFrom] is the address it came from
///    (`null` for a packet forwarded, collected or delivered locally);
///  * step 3: [Node.feedingUnderCode] (`node_codes.dart`);
///  * a post box: [NodeFirstContactBox.feedingCollected] — never direct.
///
/// Not covered: after a restart of the sender a placed message has no running
/// sending ([Node.shipmentOf] is `null`); it does not go, as with D-192 and
/// D-194.
library;

import 'dart:async';

import 'package:mycelium/code_send_held_now.dart' show handBackOnce;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_ended.dart' show MailboxEnded;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/message.dart' show Outbound;
import 'package:mycelium/node_first_contact_box.dart' show NodeFirstContactBox;
import 'package:mycelium/node_helpers.dart' show hexFrom;

extension PlacedAgainDirect on Mailbox {
  /// Whether the acknowledgement of [out] being fed right now came on step 1
  /// or 3 — not from a post box, not from another identity of this node.
  bool receiptCameDirect(Outbound out) =>
      !node.feedingCollected &&
      (out.acknowledgedFrom != null || node.feedingUnderCode);

  /// A receipt of this identity closed [out] (`MailboxInbound.receiptArrived`).
  /// Came it directly, each placed, unacknowledged message to the same
  /// recipient goes once more on steps 1 and 3. The way is read now; the
  /// sending follows in a microtask, after the receipt is done — an error
  /// here must not reach the dispatcher, which would try the receipt on the
  /// next identity (`identity.dart` [Dispatcher.distribute]).
  void placedAgainOnDirectReceipt(Outbound out) {
    if (!receiptCameDirect(out)) return;
    final to = out.to;
    scheduleMicrotask(() {
      if (ended) return; // wiped identity: nothing goes again
      try {
        for (final e in historyFor(to).openOutbounds.toList()) {
          final hex = hexFrom(e.identifier);
          final s = node.shipmentOf(hex);
          if (s == null || s.finished || s.placed != true || s.target.signal) {
            continue;
          }
          if (!handBackOnce(s)) continue;
          report?.call('$hex is placed and not acknowledged — the '
              'acknowledgement of ${identifierFrom(to).substring(0, 8)} '
              'came directly: once more on steps 1 and 3 (§9.3, S470 F-9 a)');
          sendStepThreeHeldNow(to, s);
        }
      } on Object catch (err) {
        report?.call('Placed again on a direct acknowledgement failed: $err');
      }
    });
  }
}
