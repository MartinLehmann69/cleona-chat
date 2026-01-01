/// The delivery receipt `0x11` coming in, and the one-time prekeys a message
/// or a receipt carries (V4.2 §9.2 "The acknowledgement", its table; §4.6 "How
/// a batch travels", item 3; §4.3 "The capsule rides along until it is
/// acknowledged"). Out of `message.dart` for its line budget (S447 U-0 P6).
///
/// What a receipt does, in this order: the renewal part (D-161) and the
/// batch it carries are taken first — whatever its identifier names, an
/// unknown identifier and a duplicate included (§9.2 table); the key it was
/// opened against is consumed (§4.6 item 3); then it closes its open
/// outbound, and with it the batch and the capsule that outbound carried are
/// confirmed ([MessagePrekeys.acknowledged]).
library;

import 'dart:typed_data';

import 'package:mycelium/card.dart' show CardAddress;
import 'package:mycelium/envelope.dart';
import 'package:mycelium/kinds.dart' as kinds;
import 'package:mycelium/message.dart';
import 'package:mycelium/message_plaintext.dart';
import 'package:mycelium/prekey_rider.dart' show messagePrekeysOf, prekeyKeyFields;

/// The key fields of the sealed [plaintext] of a delivery of [kind] (`null`:
/// a message or receipt): its batch, then — in a day-key message — the day
/// keys (§4.4.3). Null where it carries none.
Uint8List? messageKeyFields(Uint8List plaintext, int? kind) {
  final p = messagePlaintextRead(plaintext);
  return prekeyKeyFields(p.batch, kind == kinds.kDayKey ? p.rest : null);
}

extension MessageReceipt on Messages {
  /// A batch in [p] from [sender] goes to the one-time prekeys — taken only
  /// where a signature covers it (§4.4.3, D-161 Rule A).
  void batchHeard(Address sender, MessagePlaintext p, Opened o) {
    if (p.batch case final b?) {
      messagePrekeysOf(me)?.batchCame(sender, b, !o.tagged || o.keySigned);
    }
  }

  /// A receipt `0x11` — see the file header.
  void receiptCame(Uint8List packet, CardAddress? origin) {
    final env = Uint8List.sublistView(packet, 1);
    final o = Envelope.open(
        envelope: env, recipient: me, keyFields: (t) => messageKeyFields(t, null));
    final p = messagePlaintextRead(o.plaintext), sender = o.sender;
    if (p.part case final r?) onPart?.call(sender, r, !o.tagged);
    final identifier = p.identifier;
    if (p.rest.isNotEmpty) {
      throw MessageError('Receipt with ${p.rest.length} B after the list');
    }
    batchHeard(sender, p, o);
    messagePrekeysOf(me)?.stored(env, identifier); // §4.6 item 3: its key is consumed
    final outbound = openOf(identifier);
    if (outbound == null) {
      final late = onReceiptUnknown;
      report?.call('Receipt ${identifierShort(identifier)} without open outbound '
          '— ${late == null ? 'discarded' : 'handed to the application'}');
      // Eight zero bytes: the answer to an own `0x23` — its list is the
      // point (§8.1), heard before the edge it starts.
      final zero = identifier.every((b) => b == 0);
      if (zero) {
        heard(sender, p);
        onWhereAreYouAnswer?.call(sender);
      }
      final first = late?.call(identifier, sender) ?? false;
      // A duplicate's stamped list is heard too; the stamp decides (F10).
      if (first || (p.stamp != null && !zero)) heard(sender, p);
      return;
    }
    // Only the one to whom the message went may receipt — the IDENTITY, not
    // the KEM generation: whoever rotated between sending and receipting
    // receipts with a new address (S385, E1).
    if (!sender.sameIdentity(outbound.to)) {
      report?.call('Receipt ${identifierShort(identifier)} from someone else '
          '— discarded');
      return;
    }
    heard(sender, p); // the first: it closes the open outbound below
    outbound.state = DeliveryState.delivered;
    outbound..acknowledgedAt = DateTime.now()..acknowledgedFrom = origin;
    if (outbound.carriedChain) me.book.chainArrived(sender);
    messagePrekeysOf(me)?.acknowledged(outbound); // its batch and capsule arrived
    openEnd(identifier);
    report?.call('message ${identifierShort(identifier)} delivered');
    onReceipt?.call(outbound);
    onReceiptToMailbox?.call(outbound);
  }
}
