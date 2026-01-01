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
///     rides again in every envelope to it, E-A7) and "day keys due", every
///     group pair to "day keys due" (S459 GP-ROT); the
///     round of the own one-time prekeys is raised and the own stock
///     discarded (§4.6, §14.3, `prekey_round.dart`);
///  3. every standing invitation is revoked (§15.3, E-A3): its line and card
///     name this identity's old bundle, and its secrets may be in the hands
///     that caused the rotation; new ones are issued by the user;
///  4. the new day keys go to every contact and group pair at once,
///     regardless of the 14-day rule (§8.2);
///  5. every open own message goes out again, sealed and signed with the
///     new keys — also what is running (under the old keys it would be
///     superseded at a contact that adopted the new ones).
///
/// THE START MAKES UP FOR IT (S477 L-1). The app stores the new keys first;
/// if the process ends before this mailbox took them, or none was attached,
/// the next start gives the mailbox the new keys and with them a
/// [KeyTakeover]: [MailboxRotation.rotationCatchUp] does steps 2 and 3, and
/// the start edge that follows does 4 and 5.
///
/// It sends NO announcement: that is the app's KEY_ROTATION_BROADCAST,
/// sent after this call — its envelope is the first to carry the chain.
library;

import 'dart:typed_data';

import 'package:mycelium/envelope.dart';
import 'package:mycelium/mailbox.dart';
import 'package:mycelium/mailbox_group_pair.dart' show MailboxGroupPair;
import 'package:mycelium/mailbox_pair_renewal.dart' show MailboxPairRenewal;
import 'package:mycelium/mailbox_invitation.dart' show MailboxInvitation;
import 'package:mycelium/mailbox_outbound.dart' show MailboxOutbound;
import 'package:mycelium/mailbox_pair.dart' show MailboxPair;
import 'package:mycelium/mailbox_start.dart' show MailboxDetails;
import 'package:mycelium/day_key_notice.dart' show DayKeyNotice;
import 'package:mycelium/memory_contact.dart' show contactWithChainState;
import 'package:mycelium/prekey_handover.dart' show PrekeyHandover;
import 'package:mycelium/prekey_round.dart' show MailboxPrekeyRound;

/// A change of the signing keys the application stored and this mailbox may
/// not have taken over (§4.5.4) — given with the registration
/// ([keyTakeoverGive]). [fromSibling], [renewalRoot] and [prekeyRound] as in
/// [MailboxRotation.identityRotate].
class KeyTakeover {
  /// The day-key seed of the replaced signing key; `null`: the replaced day
  /// values are not asked (§13.2.2) — also not under an older seed kept here.
  final PreviousDaySeed? previousDaySeed;
  final bool fromSibling;
  final Uint8List? renewalRoot;
  final int? prekeyRound;

  /// Called in the same synchronous stretch in which the last step that
  /// changes what this mailbox keeps ended — the application closes its note
  /// here. No receipt is processed in between: a second [pairRenew] after
  /// the part was shown would lose the previous one.
  final void Function()? taken;

  const KeyTakeover(
      {this.previousDaySeed,
      this.fromSibling = false,
      this.renewalRoot,
      this.prekeyRound,
      this.taken});
}

/// Per registration, like the prekey store (`prekeyStoreGive`).
final Expando<KeyTakeover> _given = Expando('keyTakeoverGiven');

/// Hands [t] to the mailbox that registers with [a]; returns [a].
MailboxDetails keyTakeoverGive(MailboxDetails a, KeyTakeover? t) {
  _given[a] = t;
  return a;
}

/// What the caller gave for [a], or `null`.
KeyTakeover? keyTakeoverGiven(MailboxDetails a) => _given[a];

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
    // S462 L10-8 measurement M-2, log only: how long this call holds the
    // event loop, split by step (everything here runs synchronously).
    final clock = Stopwatch()..start();
    var mark = 0;
    final steps = <String>[];
    void step(String name) {
      final t = clock.elapsedMilliseconds;
      steps.add('$name ${t - mark}');
      mark = t;
    }

    identity.postBox.signingAdopt(fresh,
        now: now, askPreviousDayValues: askPreviousDayValues);
    final revoked = _rotationState(
        fromSibling: fromSibling,
        renewalRoot: renewalRoot,
        prekeyRound: prekeyRound,
        now: now,
        step: step);
    final sent = fromSibling ? 0 : dayKeyDistribute(now: now);
    step('day keys');
    giveUpAgain(reseal: true);
    step('open again');
    report?.call('emergency key rotation taken over: chain '
        '${identity.postBox.address.chain.length} link(s), day keys to '
        '$sent contact(s) and group pair(s), $revoked invitation(s) revoked '
        '(§4.5.4, §15.3)');
    report?.call('emergency key rotation on the main loop: '
        '${clock.elapsedMilliseconds} ms (${steps.join(', ')} ms)');
  }

  /// At the registration, before this mailbox sends anything: the steps the
  /// last run did not get to (library comment). The post box already carries
  /// the new keys; the day keys and the open messages go with the start edge
  /// that follows (`HostCodes.codesAdmit`, `Host.start`).
  void rotationCatchUp(KeyTakeover t) {
    try {
      identity.postBox.previousDaySeedKeep(t.previousDaySeed);
      final revoked = _rotationState(
          fromSibling: t.fromSibling,
          renewalRoot: t.renewalRoot,
          prekeyRound: t.prekeyRound,
          again: true);
      t.taken?.call();
      report?.call('key change of the last run taken over at the start: chain '
          '${identity.postBox.address.chain.length} link(s), $revoked '
          'invitation(s) revoked (§4.5.4, §15.3)');
    } catch (e) {
      report?.call('key change of the last run NOT taken over ($e) — again at '
          'the next start');
    }
  }

  /// The steps behind the new keys that send nothing; returns the number of
  /// invitations revoked. [again]: the start repeats them — a prekey round
  /// already at [prekeyRound] was taken by the last run and stays.
  int _rotationState(
      {required bool fromSibling,
      Uint8List? renewalRoot,
      int? prekeyRound,
      DateTime? now,
      bool again = false,
      void Function(String)? step}) {
    placingsGo(); // §9.3: before the new keys are stored
    ownPostBoxSave();
    for (final k in contacts) {
      contactPut(
          contactWithChainState(k, acked: false, dayKeysDue: !fromSibling));
    }
    // §8.2: "to every contact and group pair regardless of that age" (S459 GP-ROT).
    if (!fromSibling && groupPairs.isNotEmpty) {
      for (final p in groupPairs) {
        p.dayKeySent = null;
      }
      groupPairsSave();
    }
    step?.call('adopt');
    if (renewalRoot != null) pairRenew(renewalRoot); // §4.3, D-161
    step?.call('renewal');
    // §4.6, §14.3: the round is raised and the own one-time prekeys go —
    // whoever forced the rotation may hold them. Before the day keys, so
    // that their message carries a batch of the new round (§8.2).
    final taken =
        again && prekeyRound != null && prekeys.store.round() >= prekeyRound;
    if (!taken &&
        (prekeyRound == null ||
            !prekeys.prekeyRoundTake(prekeyRound, now: now))) {
      prekeyRoundRaise(now: now);
    }
    step?.call('prekeys');
    dayKeyNoticesForget(); // the notices under way carry the old keys
    final revoked = allInvitationsRevoke();
    node.codeRoute.codesChanged();
    step?.call('invitations');
    return revoked;
  }
}
