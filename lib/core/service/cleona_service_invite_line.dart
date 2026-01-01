// S449 G-4 (V4.2 §14.7 Type 14 INVITE_LIST; §15.3 "Revocation"; §14.3
// "Return"; S447-VORLAGE-ZWEITES-GERAET §2.2) — the invitation list on the
// own line.
//
// The list is that of the invitation card (§15.2, `p.identity.invitations`);
// what travels and how two lists compare stands in
// `lib/core/contact/invite_store.dart` ([InviteList], [inviteListCompare]),
// what this device remembers about it in [InviteLineState]. This file
//
//  * places the list to each other own device when an invitation is issued
//    or revoked here ([_inviteLineIssued], [_inviteLineRevoked]);
//  * takes a Type 14 in ([_handleInviteList]): a revocation it does not know
//    it takes at once — the held invitation loses its record and key pair,
//    a request on it is refused silently (§15.3) — an invitation it does not
//    hold it does not take up, and it answers the sender with its own list
//    where the revocations differ (the answer is the confirmation; Twin-Sync
//    carries no receipt, §9.2);
//  * at the attach of a device that collected nothing for more than 7 days
//    places the list marked "back" and accepts no invitation request until
//    an answer arrived ([_inviteLineSettle], [_inviteLineHolds]);
//  * keeps an acceptance asked for while that wait holds and carries it out
//    once the wait ends ([_inviteLineHold], [_inviteLineRelease]) — the
//    request is not used up, it waits in the buffer (§15.4) and is accepted
//    after the reconciliation, as §15.3 orders ("reconciles the invitation
//    list before accepting any request");
//  * names the own revocations that not every other device has confirmed
//    ([_inviteRevokedSyncing]) — "revoked, synchronization in progress".
//
// With ONE device nothing here sends anything (working rule 5). No clock:
// every send hangs on an issue, a revocation, a received list or a start.

part of 'cleona_service.dart';

/// Per service: the mailbox whose attach was settled.
class _InviteLineRun {
  Object? mailbox;
}

final Expando<_InviteLineRun> _inviteLineRuns = Expando('invite line');

/// Which acceptance was held while the invitation list was being
/// reconciled — each is carried out by the path it came from:
///  * [accept]: `acceptContactRequest` (the user's tap, a card handed over
///    in person, a distress take-back) — the invitation is consumed (§15.4);
///  * [recontact]: a request from an accepted contact with the same keys,
///    answered without consuming the invitation (§15.5 re-contact);
///  * [mutual]: the answer to the own join arrived while the counterpart's
///    request on an own card waits (§15.5 mutual requests) — consumed.
enum _InviteHeld { accept, recontact, mutual }

/// Rows `a:<UserID hex>` in [InviteLineState.area] — one held acceptance
/// per requester; in the store so that a restart before the answer keeps it.
const String _kInviteHeldPrefix = 'a:';

extension CleonaServiceInviteLine on CleonaService {
  InviteLineState get _inviteLine => InviteLineState(store);

  int get _inviteNowSeconds => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// The other own devices that take part in the own line (DeviceIDs, hex).
  List<String> _inviteLineOthers() => [
        for (final d in _devices.values)
          if (!d.isThisDevice &&
              d.deviceId != _localDeviceId &&
              _ownLineDeviceId(d.deviceId) != null)
            d.deviceId,
      ];

  /// A mycelium invitation's fields as an entry of the list — the code
  /// becomes the identifier and goes no further.
  InviteListItem _inviteItemOf(
          {required Uint8List code,
          required int expiryUnixSeconds,
          required bool open,
          required String label,
          bool revoked = false,
          int? atMs}) =>
      InviteListItem(
        id: _invitationId(code),
        expiryUnixSeconds: expiryUnixSeconds,
        open: open,
        label: label,
        revoked: revoked,
        atMs: atMs,
      );

  /// The list as it stands on this device: the held invitations (standing
  /// and revoked) and the revocations it learned of invitations it does not
  /// hold — each only while within expiry + 7 d.
  InviteList _inviteListHere({bool back = false}) {
    final p = myceliumMailbox;
    final now = _inviteNowSeconds;
    final line = _inviteLine;
    final revs = line.revocations();
    final items = <String, InviteListItem>{};
    if (p != null) {
      for (final e in p.identity.invitations.all) {
        if (e.distress) continue;
        final id = _invitationId(e.code);
        final known = revs[id]?.item;
        final item = known ??
            _inviteItemOf(
                code: e.code,
                expiryUnixSeconds: e.expiryUnixSeconds,
                open: e.kind == mycelium.Kind.open,
                label: e.label,
                revoked: e.revoke,
                atMs: e.revoke ? null : line.issuedAt(id));
        if (item.liveAt(now)) items[id] = item;
      }
    }
    for (final r in revs.values) {
      if (r.item.liveAt(now)) items.putIfAbsent(r.item.id, () => r.item);
    }
    return InviteList(items.values.toList(growable: false), back: back);
  }

  /// Places the list to [to] alone (an answer) or to each other own device.
  /// Returns how many deposits went out; with no other device none.
  Future<int> _inviteListSend(
      {required String why, bool back = false, String? to}) async {
    if (_disposed) return 0;
    final others = _inviteLineOthers();
    if (others.isEmpty) return 0;
    final list = _inviteListHere(back: back);
    final payload = Uint8List.fromList(list.encode());
    final syncId = SodiumFFI().randomBytes(16);
    _processedSyncIds[bytesToHex(syncId)] = DateTime.now().millisecondsSinceEpoch;
    final envelope = buildTwinSyncEnvelope(
      syncId: syncId,
      deviceId: hexToBytes(_localDeviceId),
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      syncType: proto.TwinSyncType.INVITE_LIST,
      payload: payload,
      where: _ownWhereWires(), // §14.7, D-46
    );
    bool ok;
    try {
      ok = await _myceliumOwnSend(
          messageType: proto.MessageType.MT_TWIN_SYNC,
          payload: envelope,
          targetDeviceId: to == null ? null : hexToBytes(to));
    } catch (e) {
      _log.warn('§15.3: Type 14 ($why) not placed: $e');
      return 0;
    }
    final revoked = list.items.where((i) => i.revoked).length;
    _log.info('§15.3: Type 14 ($why) ${ok ? 'placed' : 'NOT placed'}'
        '${to == null ? ' to ${others.length} device(s)' : ' for ${to.substring(0, 8)}'}'
        ' — ${list.items.length - revoked} standing, $revoked revoked'
        '${back ? ', back' : ''} (${payload.length} B)');
    return ok ? (to == null ? others.length : 1) : 0;
  }

  /// An invitation was issued here (`_cardIssue`).
  void _inviteLineIssued(Uint8List code, int expiryUnixSeconds) {
    try {
      _inviteLine.issued(_invitationId(code),
          DateTime.now().millisecondsSinceEpoch, expiryUnixSeconds);
    } catch (e) {
      _log.warn('§15.3: issue time not kept: $e');
    }
    if (_inviteLineOthers().isEmpty) return;
    unawaited(_inviteListSend(why: 'issued'));
  }

  /// Invitations [items] were revoked here (`_cardRevoke`,
  /// `_cardAllRevoke`): each waits for every other device to name it.
  void _inviteLineRevoked(List<InviteListItem> items) {
    if (items.isEmpty) return;
    final at = DateTime.now().millisecondsSinceEpoch;
    try {
      final line = _inviteLine;
      for (final i in items) {
        line.keep(InviteLineRevocation(i.asRevoked(at), own: true));
      }
      line.prune(_inviteNowSeconds);
    } catch (e) {
      _log.warn('§15.3: revocation not kept for the own devices: $e');
    }
    if (_inviteLineOthers().isEmpty) return;
    onStateChanged?.call();
    unawaited(_inviteListSend(why: 'revoked'));
  }

  /// A Type 14 from own device [deviceIdHex] (§14.7). Does not throw.
  void _handleInviteList(List<int> payload, String deviceIdHex) {
    final p = myceliumMailbox;
    if (p == null) return;
    if (deviceIdHex == _localDeviceId || !_devices.containsKey(deviceIdHex)) {
      _log.warn('Twin INVITE_LIST from ${deviceIdHex.substring(0, 8)}: not '
          'another device of the set — dropped');
      return;
    }
    final InviteList theirs;
    try {
      theirs = InviteList.decode(payload);
    } on FormatException catch (e) {
      _log.warn('Twin INVITE_LIST: $e — dropped');
      return;
    }
    try {
      final now = _inviteNowSeconds;
      final line = _inviteLine..hear(deviceIdHex);
      line.prune(now);
      final cmp = inviteListCompare(
          known: _inviteListHere().revokedAt(now),
          theirs: theirs,
          nowUnixSeconds: now);
      // §15.3: a revocation is taken at once — the held invitation loses its
      // record and key pair; one this device does not hold it keeps as a
      // revocation only (it is not taken up, §14.7).
      for (final item in cmp.adopt) {
        for (final e in p.identity.invitations.all) {
          if (e.revoke || _invitationId(e.code) != item.id) continue;
          mycelium.MailboxInvitation(p).invitationRevoke(e.code);
        }
        line.keep(InviteLineRevocation(item, named: {deviceIdHex}));
      }
      var changed = cmp.adopt.isNotEmpty;
      final revs = line.revocations();
      for (final id in theirs.revokedAt(now)) {
        final r = revs[id];
        if (r != null && r.named.add(deviceIdHex)) {
          line.keep(r);
          changed = true;
        }
      }
      if (line.back) {
        changed = true;
        _log.info('§15.3: the invitation list of ${deviceIdHex.substring(0, 8)} '
            'arrived — invitation requests are accepted again');
        // After the revocations above: a held request on an invitation that
        // was just revoked is refused by mycelium, not accepted.
        _inviteLineRelease(line);
      }
      _log.info('§15.3: Type 14 from ${deviceIdHex.substring(0, 8)} — '
          '${theirs.items.length} entr${theirs.items.length == 1 ? 'y' : 'ies'}'
          '${theirs.back ? ', back' : ''}, ${cmp.adopt.length} revocation(s) '
          'taken${cmp.answer ? ', answered' : ''}');
      if (changed) onStateChanged?.call();
      if (cmp.answer) {
        unawaited(_inviteListSend(why: 'answer', to: deviceIdHex));
      }
    } catch (e) {
      _log.warn('Twin INVITE_LIST from ${deviceIdHex.substring(0, 8)} not '
          'taken: $e');
    }
  }

  /// At the attach (from `_pairRenewalSettle`, once per mailbox): a device
  /// that collected nothing for more than 7 days — or that is still waiting
  /// from its last run — places its list marked "back" (§14.3 "Return",
  /// §15.3 "reconciles the invitation list before accepting any request").
  /// The wait is set only where another own device has ever sent a Type 14:
  /// an earlier 4.2 device skips the type and would never answer.
  void _inviteLineSettle() {
    final p = myceliumMailbox;
    if (p == null || !_devices.containsKey(_localDeviceId)) return;
    final run = _inviteLineRuns[this] ??= _InviteLineRun();
    if (identical(run.mailbox, p)) return;
    run.mailbox = p;
    try {
      final line = _inviteLine;
      final others = _inviteLineOthers();
      if (others.isEmpty) {
        _inviteLineRelease(line);
        return;
      }
      if (!_collectedNothingLong() && !line.back) {
        _inviteLineRelease(line); // held rows of an earlier run, if any
        return;
      }
      final wait = others.any(line.heard);
      if (wait) {
        line.back = true;
      } else {
        _inviteLineRelease(line);
      }
      _log.info('§15.3: back after a long absence — the invitation list goes '
          'to the own devices; ${wait ? 'invitation requests wait for the '
              'answer' : 'no own device has sent a Type 14 yet, so none '
              'would answer: requests are not held'}');
      unawaited(_inviteListSend(why: 'back', back: true));
    } catch (e) {
      _log.warn('§15.3: the invitation list at the start not placed: $e');
    }
  }

  /// Whether this device waits for the answer to its "back" list — then it
  /// accepts no invitation request (`_myceliumRequestDecide`).
  bool get _inviteLineHolds {
    try {
      return _inviteLine.back;
    } catch (_) {
      return false;
    }
  }

  /// An acceptance of the request from [hex] was asked for while
  /// [_inviteLineHolds]: kept until the wait ends ([_inviteLineRelease]).
  /// The request stays in mycelium's buffer, unconsumed (§15.4).
  void _inviteLineHold(String hex, _InviteHeld how) {
    try {
      store.putEntry(InviteLineState.area, '$_kInviteHeldPrefix$hex',
          {'k': how.name, 'at': DateTime.now().millisecondsSinceEpoch});
    } catch (e) {
      _log.warn('§15.3: held acceptance of ${hex.substring(0, 8)} not kept: $e');
    }
  }

  /// The user declined [hex]: a held acceptance of it is void.
  void _inviteLineUnhold(String hex) {
    try {
      final s = storeOrNull;
      if (s?.entry(InviteLineState.area, '$_kInviteHeldPrefix$hex') == null) {
        return;
      }
      s!.removeEntry(InviteLineState.area, '$_kInviteHeldPrefix$hex');
    } catch (e) {
      _log.warn('§15.3: held acceptance of ${hex.substring(0, 8)} not dropped: $e');
    }
  }

  /// Whether an acceptance of the request from [hex] is held.
  bool _inviteLineHeld(String hex) {
    try {
      return storeOrNull?.entry(
              InviteLineState.area, '$_kInviteHeldPrefix$hex') !=
          null;
    } catch (_) {
      return false;
    }
  }

  /// Ends the wait of [line] and carries out every held acceptance by the
  /// path it came from — the event is the answer list (or the end of the
  /// wait without one: no other own device, none that would answer). Each
  /// row is dropped before its acceptance runs, so none runs twice.
  void _inviteLineRelease(InviteLineState line) {
    if (line.back) line.back = false;
    final Map<String, Map<String, dynamic>> rows;
    try {
      rows = store.loadArea(InviteLineState.area);
    } catch (e) {
      _log.warn('§15.3: held acceptances not readable: $e');
      return;
    }
    for (final e in rows.entries) {
      if (!e.key.startsWith(_kInviteHeldPrefix)) continue;
      final hex = e.key.substring(_kInviteHeldPrefix.length);
      try {
        store.removeEntry(InviteLineState.area, e.key);
      } catch (err) {
        _log.warn('§15.3: held acceptance of ${hex.substring(0, 8)} not '
            'dropped, not carried out: $err');
        continue;
      }
      final how = _InviteHeld.values.asNameMap()[e.value['k']];
      final c = _contacts[hex];
      _log.event('§15.3: invitation list reconciled — held acceptance '
          '(${how?.name ?? '?'}) of ${hex.substring(0, 8)} carried out');
      switch (how) {
        case _InviteHeld.accept:
          unawaited(acceptContactRequest(hex));
        case _InviteHeld.recontact:
          if (c != null && c.status == 'accepted') {
            _myceliumRequestDecide(c, accept: true, recontact: true);
          }
        case _InviteHeld.mutual:
          if (c != null && c.status == 'accepted') _myceliumOwnQuestionAnswer(c);
        case null:
          break;
      }
    }
  }

  /// The invitations revoked here that not every other device has named
  /// revoked yet (§15.3 "partially revoked").
  List<StandingInvitation> _inviteRevokedSyncing() {
    final others = _inviteLineOthers();
    if (others.isEmpty) return const [];
    try {
      final now = _inviteNowSeconds;
      return [
        for (final r in _inviteLine.revocations().values)
          if (r.item.liveAt(now) && r.pendingFor(others))
            StandingInvitation(
              id: r.item.id,
              kind: r.item.open ? InvitationKind.open : InvitationKind.single,
              expiryUnixSeconds: r.item.expiryUnixSeconds,
              accepted: 0,
              maxAcceptances: 1,
              label: r.item.label,
            ),
      ];
    } catch (e) {
      _log.warn('§15.3: revocations in synchronization not readable: $e');
      return const [];
    }
  }
}
