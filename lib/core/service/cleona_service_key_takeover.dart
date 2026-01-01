// V4.2 §4.5.4, §14.4, §14.5 — what is still owed after this device changed
// the signing keys (S477 L-1, L-2).
//
// An Emergency Key Rotation has three parts: the app stores the new keys, the
// mailbox takes them over (`mailbox_rotation.dart`), the contacts are told.
// Until S477 an end of the process between them lost the rest for good: the
// next start signed with the new keys, but no contact got the chain, the day
// keys or the announcement, and post under the replaced keys was not asked
// any more. The same without any crash when no mailbox was attached.
//
// Now the keys are written together with a NOTE of what is owed
// ([IdentityContext.areaKeyTakeover]), and the next start makes up for it:
//  1. [keyTakeoverForMailbox]: the mailbox gets the open note with its
//     registration and does its part before it sends anything;
//  2. [_keyTakeoverMailboxDone]: its part is done — the seed leaves the note;
//  3. [_rotationAnnounce]: the contacts are told, once the mailbox is
//     attached; then the note goes.
//
// The note's fields:
//   ed         the signing key it belongs to (hex)
//   seed/until day-key seed of the replaced key, and until when it is asked
//              (§8.2); absent where it is not asked (§13.2.2)
//   renew      whether the renewal root in force belongs to this change (§4.3)
//   round      the prekey round the key packages carried (§14.3)
//   mailbox    `true` once the mailbox did its part
//   broadcast  the KEY_ROTATION_BROADCAST (hex)
//   set        a lock-out's device set change (§14.5): its reserved number and
//              the countersignatures; absent: the set goes under a new number
//
// Its content is NEVER logged and never handed to another device: it names a
// secret. The area is not in `_kHandoverAreas`.

part of 'cleona_service.dart';

/// The device set change of a lock-out (§14.5, §14.8): the number reserved
/// when its round began and the countersignatures over exactly that number.
typedef _DeviceSetChange = ({int? seq, List<RotationApprovalToken> approvals});

extension CleonaServiceKeyTakeover on CleonaService {
  /// The note of a key change this device is about to store. Called BEFORE
  /// the change: it reads the seed of the key that is replaced. The caller
  /// adds `ed` when the new keys stand.
  ///
  /// A change the mailbox never took over is still open: then the contacts
  /// know only the day values of the key before THAT one, so its seed stays —
  /// and so does a device set it still owed, unless this change brings one.
  Map<String, dynamic> _keyTakeoverNote({
    required Uint8List broadcast,
    required bool askPreviousDayValues,
    required bool renews,
    required int? prekeyRound,
    required _DeviceSetChange? setChange,
  }) {
    final open = identity.keyTakeoverOpen;
    final owed = open != null &&
            open['mailbox'] != true &&
            open['ed'] == bytesToHex(identity.ed25519PublicKey)
        ? open
        : null;
    final Object? owedSet = owed == null ? null : owed['set'];
    final Object? set = setChange == null
        ? owedSet
        : {
            'seq': ?setChange.seq,
            'approvals': [
              for (final t in setChange.approvals)
                bytesToHex(Uint8List.fromList(t.toProto().writeToBuffer()))
            ],
          };
    return {
      if (owed != null) ...{
        'seed': ?owed['seed'],
        'until': ?owed['until'],
      } else if (askPreviousDayValues) ...{
        'seed': bytesToHex(Uint8List.fromList(
            Uint8List.sublistView(identity.ed25519SecretKey, 0, 32))),
        'until': DateTime.now().millisecondsSinceEpoch +
            kKemRotationInterval.inMilliseconds,
      },
      'renew': renews,
      'round': ?prekeyRound,
      'broadcast': bytesToHex(broadcast),
      'set': ?set,
    };
  }

  /// What the mailbox that registers now has to make up for, `null` when it
  /// took the last change over. Called by `mailboxDetailsFor`.
  ///
  /// A note of other keys is removed: they are not the ones in force any
  /// more. A seed whose 7 days are over leaves the store here.
  mycelium.KeyTakeover? keyTakeoverForMailbox() {
    var note = identity.keyTakeoverOpen;
    if (note == null) return null;
    if (note['ed'] != bytesToHex(identity.ed25519PublicKey)) {
      _log.info('§4.5.4: a note of an earlier key change does not belong to '
          'the keys in force — removed');
      identity.keyTakeoverPut(null);
      return null;
    }
    if (note['mailbox'] == true) return null;
    final until = note['until'] as int?;
    if (until != null && DateTime.now().millisecondsSinceEpoch >= until) {
      note = {...note}
        ..remove('seed')
        ..remove('until');
      identity.keyTakeoverPut(note);
    }
    final seed = note['seed'] as String?;
    return mycelium.KeyTakeover(
        previousDaySeed: seed == null || until == null
            ? null
            : (seed: hexToBytes(seed), until: until),
        renewalRoot: note['renew'] == true ? identity.renewalRoot : null,
        prekeyRound: note['round'] as int?,
        taken: _keyTakeoverMailboxDone);
  }

  /// The mailbox did its part: the seed is the mailbox's now and leaves the
  /// note. Called in the same synchronous stretch as the mailbox's last step
  /// (`KeyTakeover.taken`).
  void _keyTakeoverMailboxDone() {
    final note = identity.keyTakeoverOpen;
    if (note == null ||
        note['ed'] != bytesToHex(identity.ed25519PublicKey)) {
      return;
    }
    identity.keyTakeoverPut({...note, 'mailbox': true}
      ..remove('seed')
      ..remove('until'));
  }

  /// At the end of the attach: tells the contacts of a change the last run
  /// did not get to announce. Not twice in one process — a mailbox attached
  /// anew (`Host.reopen`) finds the note while the sendings still run.
  void _rotationAnnounceOwed() {
    final note = identity.keyTakeoverOpen;
    if (note == null ||
        note['mailbox'] != true ||
        note['ed'] == _rotationAnnounced ||
        note['ed'] != bytesToHex(identity.ed25519PublicKey)) {
      return;
    }
    _log.info('§14.4: the key change of the last run was not announced yet — '
        'announced now');
    try {
      _rotationAnnounce(note);
    } catch (e) {
      // The start goes on: an identity that cannot announce still receives.
      _log.error('§14.4: the key change was NOT announced ($e) — again at the '
          'next start');
    }
  }

  /// Tells every contact of the key change [note] stands for: the announcement
  /// (§14.4), the device set (§14.5), the recovery bundle (§13.3.4).
  ///
  /// The note goes once every sending has ended, WHATEVER its result: kept
  /// after a failure, it would announce to every contact at each start. What
  /// was handed over once is resubmitted by the delivery layer.
  void _rotationAnnounce(Map<String, dynamic> note) {
    final ed = note['ed'] as String;
    _rotationAnnounced = ed;
    final payload = hexToBytes(note['broadcast'] as String);

    // 5. Pairwise to every accepted contact (§14.4) — AFTER applying: the
    //    envelope is sealed and signed with the NEW keys and carries the
    //    chain inside its seal (§4.5.4 "Where the chain travels: in the
    //    announcement").
    final recipient = <String>[];
    final sendings = <(String, Uint8List, Future<bool>)>[];
    for (final contact in _contacts.values) {
      if (contact.status != 'accepted') continue;
      if (contact.x25519Pk == null || contact.mlKemPk == null) continue;
      recipient.add(bytesToHex(contact.nodeId));
      // ── THE 31-DAY CLASS, AND HERE ALONE (§21.1, S361) ─────
      //
      // v4_1 lines 1007-1008 name exactly this delivery by name:
      // "**Distribution:** as a delivery of **the 31-day TTL class**,
      // pairwise to contacts, via twin sync to one's own devices."
      //
      // WHY THIS IS MORE THAN A DEADLINE. A contact who does not harvest
      // the announcement keeps writing against the OLD KEM key (§14.4:
      // "Contacts who missed the announcement lose the encryption, but
      // not addressability"). With the ordinary deadline of three days the
      // announcement would expire before a contact is back from a longer
      // holiday — and the rotation, which ran precisely because of a
      // suspected compromise, would stay invisible to them.
      //
      // NOT the routine rotation next door (`_performKeyRotation`, and
      // the latecomer copy in `_acceptContactRequest`): §4.5.4 says
      // explicitly for it "the rotation is announced pairwise as an
      // **ordinary** delivery". Both share the wire kind with this one —
      // the class hangs on the SENDING SITE, not on the type.
      final mid = SodiumFFI().randomBytes(16);
      sendings.add((
        bytesToHex(contact.nodeId),
        mid,
        sendToUser(
          recipientUserId: contact.nodeId,
          messageType: proto.MessageType.MT_KEY_ROTATION_BROADCAST,
          payload: payload,
          messageId: mid,
          management: true,
        ),
      ));
    }

    // 6. Bookkeeping for the resubmission (§26.6.2 package C). Every resend
    //    goes out in an envelope under the current keys and carries the
    //    chain until the contact acknowledged one (E-A7).
    _keyRotationRetry.startNewRotation(
      broadcastBytes: payload,
      contactNodeIdsHex: recipient,
      oldUserIdHex: identity.userIdHex,
      now: DateTime.now().millisecondsSinceEpoch,
    );
    //    Each broadcast is noted with the delivery layer's sending it went
    //    out as — its delivery state decides "not reached" (S408 P20, D-47).
    final ends = <Future<bool>>[];
    for (final (hex, mid, sent) in sendings) {
      final noted = sent.then((ok) {
        final a = _myceliumOutbounds[bytesToHex(mid)];
        if (ok && a != null) {
          _keyRotationRetry.noteSending(hex, bytesToHex(a.identifier));
        }
        return ok;
      });
      _detachedSend('MT_KEY_ROTATION_BROADCAST (emergency)', noted);
      ends.add(noted);
    }

    // 7. §14.5 path 2: the device set goes along pairwise. Without it
    //    the receiver would have no device keys after this rotation
    //    against which it could check a quorum next time. A lock-out's
    //    carries the number and the countersignatures of its round.
    final set = note['set'];
    if (set is Map) {
      ends.addAll(_announceDeviceSetToContacts(
          occasion: 'device lock-out',
          seq: set['seq'] as int?,
          approvals: [
            for (final t in set['approvals'] as List)
              RotationApprovalToken.fromProto(
                  proto.RotationApprovalToken.fromBuffer(
                      hexToBytes(t as String)))
          ]));
    } else {
      ends.addAll(_announceDeviceSetToContacts(occasion: 'key rotation'));
    }
    _log.info('§14.4: key rotation broadcast to ${recipient.length} '
        'contact(s) pairwise');

    // 8. §13.3.4 "At a rotation": the bundle is placed at once, outside the
    //    3-day cadence — a bundle with the replaced keys restores nothing
    //    (D-33). While the box searches (the recovery case), nothing is laid.
    final bundle = recoveryBox;
    if (bundle != null) unawaited(bundle.depositSoon());

    unawaited(Future.wait([
      for (final e in ends) e.catchError((Object _) => false) // logged above
    ]).then((_) => _keyTakeoverClose(ed)));
  }

  /// Removes the note of the change to [ed] — not the one of a later change.
  void _keyTakeoverClose(String ed) {
    try {
      if (identity.keyTakeoverOpen?['ed'] == ed) identity.keyTakeoverPut(null);
    } catch (e) {
      // The process is ending and the store is closed: the next start
      // announces once more, which a contact takes as a repetition.
      _log.warn('§14.4: the note of the key change stays ($e)');
    }
  }
}
