/// The Emergency Key Rotation of a RUNNING mailbox (V4.2 §4.5.4, §8.2,
/// §15.3; D-33, proposal A step 3).
///
/// Until S398 the delivery layer learned new signing keys only at the next
/// start: the running post box kept signing with the replaced keys, a
/// contact that had already adopted the new ones discarded every envelope,
/// and whoever held the old keys kept reading along
/// (`berichte/S398-ROTATION-REST.md`, finding 3).
///
/// What the rotation does here, in this order:
///  1. the post box takes the new keys and the chain the app made
///     ([PostBox.signingAdopt]) — identifier and founding key stay, the
///     current KEM generation and day-key seed become the previous ones;
///  2. every contact is set back to "chain not acknowledged" (the chain
///     rides again in every envelope to it, E-A7) and "day keys due"; the
///     round of the own one-time prekeys is raised and the own stock
///     discarded (§4.6, §14.3, `prekey_round.dart`);
///  3. the new day keys go to every contact at once, regardless of the
///     14-day rule (§8.2);
///  4. every open own message goes out again, sealed and signed with the
///     new keys — also what is running (under the old keys it would be
///     superseded at a contact that adopted the new ones);
///  5. every standing invitation is revoked (§15.3, E-A3): its line and card
///     name this identity's old bundle, and its secrets may be in the hands
///     that caused the rotation; new ones are issued by the user.
///
/// It sends NO announcement: that is the app's KEY_ROTATION_BROADCAST,
/// sent after this call — its envelope is the first to carry the chain.
library;

import 'dart:typed_data';

import 'package:mycelium/envelope.dart';
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_pair_renewal.dart' show MailboxPairRenewal;
import 'package:mycelium/mailbox_invitation.dart' show MailboxInvitation;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/mailbox_pair.dart' show MailboxPair;
import 'package:mycelium/day_key_notice.dart' show DayKeyNotice;
import 'package:mycelium/memory_contact.dart' show contactWithChainState;
import 'package:mycelium/prekey_handover.dart' show PrekeyHandover;
import 'package:mycelium/prekey_round.dart' show MailboxPrekeyRound;

extension MailboxRotation on Mailbox {
  /// Takes the Emergency Key Rotation into the running mailbox — [fresh] is
  /// the app's post box after `rotateIdentityFull` (`postBoxFrom`). Throws
  /// [ArgumentError] if [fresh] is not this identity one rotation further;
  /// then nothing has changed. [askPreviousDayValues] `false`: a recovery
  /// without a bundle (§13.2.2) — the replaced day values are not asked.
  ///
  /// [fromSibling] `true` (§14.4 "Device side", §14.7 Type 16): another own
  /// device rotated and this one takes its keys over. The day keys follow
  /// from the signing key (§8.2) and the rotating device already sent them
  /// to every contact — this device sends none again.
  ///
  /// [renewalRoot] (V4.2 §4.3 "Renewal of the pair secret", D-161): the
  /// root the rotating device drew — every pair's own part follows from it
  /// ([MailboxPairRenewal.pairRenew]), on the sibling from the root its
  /// Type 16 carried, so both form the same parts. Taken right after the new
  /// keys and BEFORE the day keys and the open messages go out again, so that
  /// they carry the part. `null`: no renewal at this rotation (the app's
  /// rule "only while every own device has sent a Type 15", §4.3 "Within 4.2").
  ///
  /// [prekeyRound] (§14.3 "At lock-out", §14.7 Type 16, U-39): the round the
  /// rotating device drew before its key packets went
  /// (`prekeyRoundNext`) — on the rotating device and on a sibling whose
  /// packet carried it, so that every remaining device holds the same round.
  /// `null`, or a round not above the current one: this device raises its
  /// own (a packet to a device that has sent no Type 15 carries none).
  void identityRotate(PostBox fresh,
      {DateTime? now,
      bool askPreviousDayValues = true,
      bool fromSibling = false,
      Uint8List? renewalRoot,
      int? prekeyRound}) {
    identity.postBox.signingAdopt(fresh,
        now: now, askPreviousDayValues: askPreviousDayValues);
    ownPostBoxSave();
    for (final k in contacts) {
      contactPut(
          contactWithChainState(k, acked: false, dayKeysDue: !fromSibling));
    }
    if (renewalRoot != null) pairRenew(renewalRoot); // §4.3, D-161
    // §4.6, §14.3: the round is raised and the own one-time prekeys go —
    // whoever forced the rotation may hold them. Before the day keys, so
    // that their message carries a batch of the new round (§8.2).
    if (prekeyRound == null || !prekeys.prekeyRoundTake(prekeyRound, now: now)) {
      prekeyRoundRaise(now: now);
    }
    dayKeyNoticesForget(); // the notices under way carry the old keys
    final sent = fromSibling ? 0 : dayKeyDistribute(now: now);
    giveUpAgain(reseal: true);
    final revoked = allInvitationsRevoke();
    node.codeRoute.codesChanged();
    report?.call('emergency key rotation taken over: chain '
        '${identity.postBox.address.chain.length} link(s), day keys to '
        '$sent contact(s), $revoked invitation(s) revoked (§4.5.4, §15.3)');
  }
}
