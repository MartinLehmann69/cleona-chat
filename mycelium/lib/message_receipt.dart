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

/// What an acknowledgement says about the display (§9.2, §21.5.5) — asked of
/// the application, which knows the conversation and its settings.
abstract interface class DisplayMark {
  /// The display mark for the acknowledgement of [m]: `true` withheld,
  /// `false` shown, `null` none — the application's own delivery receipt then
  /// says it, or there is nothing to say. Asked before [Messages.onInbound];
  /// changes nothing.
  bool? says(Inbound m);

  /// Whether [to] has shown it reads the mark (§9.2 "Within 4.2", §16.2.5).
  bool readBy(Address to);

  /// The acknowledgement of [identifier] to [to] is about to be left in a
  /// post box: it is owed until [placed] (§9.2). Called while the message is
  /// fed, before its deletion leaves; must not throw.
  void owed(Uint8List identifier, Address to, bool withheld);

  /// Two holders hold the acknowledgement of [identifier] to [to] (§8.2).
  /// Must not throw.
  void placed(Uint8List identifier, Address to);
}

/// What an acknowledgement with a display mark says, and to whom — for the
/// node, which sees only the sealed packet (`node_receipt.dart`).
typedef OwedReceipt = ({DisplayMark by, Uint8List identifier, Address to, bool withheld});

final Expando<OwedReceipt> _owedOf = Expando('acknowledgement with a display mark');

/// Notes on [packet] what it acknowledges, and returns it. Only with a display
/// mark: without one the application's delivery receipt is stored and sent
/// again (§9.2 "Within 4.2").
Uint8List receiptNoted(Uint8List packet, DisplayMark? by, Uint8List identifier,
    Address to, bool? withheld) {
  if (by != null && withheld != null) {
    _owedOf[packet] = (by: by, identifier: identifier, to: to, withheld: withheld);
  }
  return packet;
}

/// What [receiptNoted] noted on [packet]; `null`: nothing.
OwedReceipt? owedReceipt(Uint8List packet) => _owedOf[packet];

extension MessageReceipt on Messages {
  /// The acknowledgement of a message the application held back
  /// ([Messages.receiptLater]), with its display mark — said only now, and so
  /// kept only now for a copy that can no longer be opened (§4.6 item 3).
  void receiptSendHeld(
      Uint8List identifier, Address sender, CardAddress? origin, bool? withheld) {
    if (withheld != null) messagePrekeysOf(me)?.displayKeep(sender, identifier, withheld);
    receiptSend(identifier, sender, origin, null, withheld);
  }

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
      final first = late?.call(identifier, sender, p.withheld) ?? false;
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
    acknowledged(outbound, sender, p.withheld, origin);
  }

  /// [outbound] is acknowledged by [sender] with the display mark [withheld]
  /// — here, or at another own device that handed the acknowledgement on
  /// (§14.7 Type 18; then without an [origin]).
  void acknowledged(Outbound outbound, Address sender, bool? withheld,
      [CardAddress? origin]) {
    outbound
      ..state = DeliveryState.delivered
      ..acknowledgedAt = DateTime.now()
      ..acknowledgedFrom = origin
      ..acknowledgedWithheld = withheld;
    if (outbound.carriedChain) me.book.chainArrived(sender);
    messagePrekeysOf(me)?.acknowledged(outbound); // its batch and capsule arrived
    openEnd(outbound.identifier);
    report?.call('message ${identifierShort(outbound.identifier)} delivered');
    onReceipt?.call(outbound);
    onReceiptToMailbox?.call(outbound);
  }
}
