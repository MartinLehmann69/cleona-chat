/// Forgetting deleted messages in a history (§21.5.2 level 1, §9.3) — split
/// out of `mailbox_outbound.dart` (S462: line budget of mycelium rule 2),
/// unchanged in behaviour.
library;

import 'dart:typed_data';

import 'package:mycelium/envelope.dart' show Address;
import 'package:mycelium/history.dart';
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_outbound.dart' show outboundEdgePassed;

extension MailboxForget on Mailbox {
  /// The application has deleted messages (§21.5.2 level 1: "immediately
  /// and completely"; §9.3: "the application decides when to stop … it
  /// stops the sending"). For every entry of the history with [peer] that
  /// [which] names:
  ///
  ///  * an OWN one leaves the history, and if it is still open its sending
  ///    ends HERE: the shipment is given up, a deposit not yet sent is
  ///    dropped, and nothing of it leaves again at an edge. What already
  ///    lies in a post box stays there until it expires (§21.5.2 level 3).
  ///
  /// A RECEIVED delivery has not stood in a history since S403
  /// (`history.dart`, §20.2): its identifier lives in the identity's
  /// received memory, which this forgetting does not touch — a late copy
  /// of a deleted message stays refused, and a copy of a message whose
  /// contact was deleted just the same (V-3 = a). A [which] that decides
  /// by the content therefore names own entries only.
  ///
  /// Since S401 only an OPEN own entry carries content at all
  /// (`history.dart`, V4.2 §21.4.2): what is acknowledged or given up has
  /// none left to forget, and [which] finds nothing in it.
  /// [which] decides by the content, and only the application can read that
  /// (`message.dart`): this layer does not know which entries belong to one
  /// message of the application.
  ///
  /// Returns the number of entries forgotten.
  int forget(Address peer, bool Function(HistoryEntry) which) {
    final named = historyFor(peer).forget(which);
    final gone = named.where((e) => e.outgoing).toList();
    for (final e in gone) {
      final entry = _hex(e.identifier);
      outboundEdgePassed(this).remove(entry);
      inTransit.removeWhere((shipment, u) {
        if (_hex(u.identifierInHistory) != entry) return false;
        node.shipmentEnd(shipment);
        identity.messages.giveUp(u.outbound.identifier);
        return true;
      });
    }
    if (named.isNotEmpty) {
      report?.call('${named.length} entr${named.length == 1 ? 'y' : 'ies'} '
          'forgotten in the history with '
          '${identifierFrom(peer).substring(0, 8)} (${gone.length} own)');
    }
    return named.length;
  }
}

String _hex(Uint8List b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
