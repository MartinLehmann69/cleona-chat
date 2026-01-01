/// The recovering side of a distress call: the contacts that come back
/// (V4.2 §13.4.3 "Taking a contact back", §13.5.1; D-160, S448 Notruf P5).
///
/// A contact that answers the call sends a request (2) on the call's record
/// that carries the pair secret it holds (§15.5 "pair secret"). The record
/// keeps that value per requester (`givenSecrets`, saved with the record in
/// the first-contact store, so it survives a restart); the user takes the
/// request with the ordinary decision ([MailboxInvitation.contactRequestDecide]),
/// and the answer (3) returns the SAME value — the pair, its codes and the
/// history at the contact stand as before. A request on the record without
/// the value is not taken: answering it with a fresh value would found a
/// different pair.
///
/// A separate file because `mailbox_invitation.dart` stands at its line
/// budget; it is re-exported from there.
library;

import 'dart:typed_data';

import 'package:mycelium/first_contact.dart' show ContactRequest;
import 'package:mycelium/first_contact_pair.dart'
    show givenKey, givenSecrets, givenParts, receiptHeard, ReturnedParts;
import 'package:mycelium/invitation_box_values.dart' show distressOf;
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_invitation.dart' show MailboxInvitation;

extension MailboxDistressReturn on Mailbox {
  /// The waiting requests on this identity's distress record that carry a
  /// pair secret — "[Name] was in contact with you" (§13.4.3), oldest first.
  List<ContactRequest> get distressReturning => [
        for (final a in contactRequests)
          if (distressGivenSecret(a) != null) a,
      ];

  /// [onReceipt] hears the sender ([identifierFrom]) of every receipt (4)
  /// this identity's invitations get — the pair stands on the inviting side
  /// (§13.5.1: the restore request after a distress call follows then).
  /// One listener per identity; a later call replaces it.
  void distressReceiptListen(void Function(String who) onReceipt) =>
      receiptHeard[identity.postBox] = (who) => onReceipt(identifierFrom(who));
}

/// The pair secret [a] carries when it came on a distress record, else
/// `null` (an ordinary request, or one restored without it).
Uint8List? distressGivenSecret(ContactRequest a) {
  final e = a.invitation.entry;
  if (e == null || !e.distress) return null;
  return givenSecrets[e]?[givenKey(a.who)];
}

/// The renewal parts [a] carried behind its pair secret (D-161, §4.3 "hands
/// `s_AB` and the renewal parts back during a restore"), else `null`.
ReturnedParts? distressGivenParts(ContactRequest a) {
  final e = a.invitation.entry;
  if (e == null || !e.distress) return null;
  return givenParts[e]?[givenKey(a.who)];
}

/// The issue minute of the distress record [a] came on (§13.5.1: the named
/// moment of the restore request without a bundle), else `null`.
int? distressRequestMinute(ContactRequest a) {
  final e = a.invitation.entry;
  return e == null ? null : distressOf(e)?.issueMinute;
}
