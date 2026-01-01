// The way back after a distress call, at both ends (V4.2 §13.4.3 "Taking a
// contact back", §13.4.4 F-3 a and F-4 b, §13.5.1; D-160, owner S447 E-13
// Q8.1 a, S448 E-2). S448 Notruf P5.
//
// ── THE RECOVERING DEVICE ─────────────────────────────────────────────────
//
//   * Every request on the call's record that carries a pair secret is
//     listed — "[Name] was in contact with you" ([DistressView.returning]).
//     It is taken only on the user's act, one or all at once
//     ([DistressReturnOps.distressTakeBackRun]); the answer (3) returns the
//     same pair secret (mycelium `mailbox_distress_return.dart`).
//   * Taking it notes the call's issue minute for that contact
//     ([kDistressTakenArea]); when the contact's receipt (4) arrives, the
//     restore request of §13.5.1 goes out with that minute as the named
//     moment.
//   * "Distress call sent, valid until …" ([DistressView.sentValidUntil]).
//
// ── A CONTACT ─────────────────────────────────────────────────────────────
//
//   * The calls its user decides (§13.4.4 step 5, the warning of §15.8) and
//     the warning about the own words (F-3 a) come from
//     `cleona_service_distress_answer.dart`.
//   * F-4 b: once the recovering device took it back (the answer (3) to its
//     request), every group and private channel this identity owns or
//     administers whose member list names the recovering identity becomes a
//     suggestion "Add [Name] back to [group]" ([kDistressAddBackArea]); one
//     tap sends an ordinary invite (§16.2.2), nothing is sent without it.
//
// Nothing here runs on a clock (working rule 5): every step hangs on an
// arriving packet or on the user's act.

part of 'cleona_service.dart';

/// Contact hex → `{'m': issue minute}`: taken back after a distress call, the
/// restore request waits for its receipt (4) (§13.5.1).
const String kDistressTakenArea = 'distress_taken';

/// Contact hex → `{'m': issue minute}`: this side answered the contact's
/// distress call; the answer (3) to that request is the take-back (F-4 b).
const String kDistressAnsweredArea = 'distress_answered';

/// `<group hex>:<contact hex>` → `{'g', 'c', 'ch'}`: an add-back suggestion
/// (F-4 b), until the user taps or drops it.
const String kDistressAddBackArea = 'distress_add_back';

/// The mailbox whose receipts a service listens on.
final Expando<Object> _distressReceiptOn = Expando('distressReceipt');

extension DistressReturnOps on CleonaService {
  /// The view of [DistressView] for the interface.
  DistressView get distressViewBuild {
    final s = _distress;
    final call = distressCallState;
    final now = DateTime.now();
    DateTime? own;
    for (final n in s.notices) {
      if (n.kind == DistressSeen.ownIdentity &&
          (own == null || n.at.isAfter(own))) {
        own = n.at;
      }
    }
    final seen = s.ownSeen;
    if (own != null && seen != null && !own.isAfter(seen)) own = null;
    return DistressView(
      sentValidUntil: call != null && call.validUntil.isAfter(now)
          ? call.validUntil
          : null,
      returning: [
        for (final hex in _distressReturningHexes())
          (contactHex: hex, name: _contacts[hex]?.displayName ?? ''),
      ],
      ownWordsAt: own,
      asking: [
        for (final e in s.asking.entries)
          (
            contactHex: e.value.contactHex,
            name: _contacts[e.value.contactHex]?.displayName ?? '',
            callHex: e.key,
            wasVerified: e.value.wasVerified,
          ),
      ],
      addBack: [
        for (final row in _distressStoreArea(kDistressAddBackArea).values)
          if (_distressSuggestionName(row) case final g?)
            (
              groupHex: row['g'] as String,
              groupName: g,
              contactHex: row['c'] as String,
              name: _contacts[row['c']]?.displayName ?? '',
              channel: row['ch'] == true,
            ),
      ],
    );
  }

  /// The contacts listed as coming back: a request with a pair secret on
  /// the call's record, and a `pending` contact record for it.
  List<String> _distressReturningHexes() {
    final p = myceliumMailbox;
    if (p == null) return const [];
    return [
      for (final a in mycelium.MailboxDistressReturn(p).distressReturning)
        if (_contacts[mycelium.identifierFrom(a.who)]?.status == 'pending')
          mycelium.identifierFrom(a.who),
    ];
  }

  /// §13.4.3: takes the listed contacts [hexes] back — `null` all of them
  /// (Q8.1 a). Each through the ordinary acceptance; the answer (3) carries
  /// the pair secret its request carried.
  Future<bool> distressTakeBackRun(List<String>? hexes) async {
    final listed = _distressReturningHexes();
    final todo = hexes ?? listed;
    if (todo.isEmpty) return false;
    var all = true;
    for (final hex in todo) {
      if (!listed.contains(hex)) {
        all = false;
        continue;
      }
      if (!await acceptContactRequest(hex)) all = false;
    }
    _log.event('Distress call (§13.4.3): ${todo.length} contact(s) taken '
        'back by the user${hexes == null ? ' (all)' : ''} -> '
        '${all ? 'done' : 'not every one'}');
    return all;
  }

  /// Called with every request the user accepted (`_myceliumRequestDecide`):
  /// one on the call's record notes the issue minute for the restore request
  /// that follows its receipt (§13.5.1).
  void _distressTakenNote(mycelium.ContactRequest a, String hex) {
    final minute = mycelium.distressRequestMinute(a);
    if (mycelium.distressGivenSecret(a) == null || minute == null) return;
    try {
      store.putEntry(kDistressTakenArea, hex, {'m': minute});
    } catch (e) {
      _log.warn('Distress call: take-back of ${hex.substring(0, 8)} not '
          'stored — no restore request will follow: $e');
      return;
    }
    _log.event('Distress call (§13.4.3): ${hex.substring(0, 8)} taken back '
        'with the same pair secret — the restore request follows its receipt');
  }

  /// Hangs this identity on [p]'s receipts once (§13.5.1).
  void _distressReturnAttach(mycelium.Mailbox p) {
    if (identical(_distressReceiptOn[this], p)) return;
    _distressReceiptOn[this] = p;
    mycelium.MailboxDistressReturn(p).distressReceiptListen(
        (who) => scheduleMicrotask(() => _distressReceipt(who)));
  }

  /// A receipt (4) from [who]: if it was taken back after a distress call,
  /// the pair stands — the restore request goes out, the issue minute of
  /// the call as the named moment (§13.5.1).
  void _distressReceipt(String who) {
    if (_disposed) return;
    final row = _distressStoreEntry(kDistressTakenArea, who);
    final minute = (row?['m'] as num?)?.toInt();
    if (row == null || minute == null) return;
    if (_contacts[who]?.status != 'accepted') return;
    store.removeEntry(kDistressTakenArea, who);
    _log.event('Distress call (§13.5.1): receipt of ${who.substring(0, 8)} '
        '— the pair stands, restore request');
    _catchUpRestoreAsk(who, minute * Duration.millisecondsPerMinute, null);
  }

  /// This side answered the distress call of [hex] (`_distressAnswer`).
  void _distressAnsweredNote(String hex, int issueMinute) {
    try {
      store.putEntry(kDistressAnsweredArea, hex, {'m': issueMinute});
    } catch (e) {
      _log.warn('Distress call: answer to ${hex.substring(0, 8)} not '
          'stored: $e');
    }
  }

  /// The join answering [hex]'s distress call was accepted — the recovering
  /// device took this contact back. F-4 b: suggest adding it back to every
  /// group and private channel this identity owns or administers whose
  /// member list names it. Once per answered call.
  void _distressJoinDone(String hex) {
    if (_disposed || _distressStoreEntry(kDistressAnsweredArea, hex) == null) {
      return;
    }
    store.removeEntry(kDistressAnsweredArea, hex);
    var n = 0;
    void suggest(String id, bool channel) {
      store.putEntry(kDistressAddBackArea, '$id:$hex',
          {'g': id, 'c': hex, 'ch': channel});
      n++;
    }

    for (final g in _groups.values) {
      if (g.members.containsKey(hex) && _hasGroupPermission(g, 'invite')) {
        suggest(g.groupIdHex, false);
      }
    }
    for (final c in _channels.values) {
      if (!c.isPublic &&
          c.members.containsKey(hex) &&
          _hasChannelPermission(c, 'invite')) {
        suggest(c.channelIdHex, true);
      }
    }
    _log.event('Distress call: ${hex.substring(0, 8)} took this contact back '
        '— $n add-back suggestion(s) (§13.4.4, F-4 b)');
    if (n > 0) onStateChanged?.call();
  }

  /// F-4 b: [send] — the user's tap sends an ordinary invite (§16.2.2);
  /// otherwise the suggestion is dropped. `false`: no such suggestion, or
  /// the invite was not sent (the suggestion stays).
  Future<bool> distressAddBackRun(String groupHex, String contactHex,
      {required bool send}) async {
    final key = '$groupHex:$contactHex';
    final row = _distressStoreEntry(kDistressAddBackArea, key);
    if (row == null) return false;
    if (send) {
      final ok = row['ch'] == true
          ? await inviteToChannel(groupHex, contactHex)
          : await inviteToGroup(groupHex, contactHex);
      _log.event('Distress call (F-4 b): ${contactHex.substring(0, 8)} '
          'invited back to ${groupHex.substring(0, 8)} -> $ok');
      if (!ok) return false;
    }
    store.removeEntry(kDistressAddBackArea, key);
    onStateChanged?.call();
    return true;
  }

  /// F-3 a: the user read the warning about the own words.
  bool distressOwnSeen() {
    _distress.ownSeen = DateTime.now();
    onStateChanged?.call();
    return true;
  }

  /// The name of the group or channel a suggestion names, `null` when it
  /// is gone or this identity may no longer invite there.
  String? _distressSuggestionName(Map<String, dynamic> row) {
    final id = row['g'];
    if (id is! String || row['c'] is! String) return null;
    if (row['ch'] == true) {
      final c = _channels[id];
      return c != null && _hasChannelPermission(c, 'invite') ? c.name : null;
    }
    final g = _groups[id];
    return g != null && _hasGroupPermission(g, 'invite') ? g.name : null;
  }

  Map<String, dynamic>? _distressStoreEntry(String area, String key) {
    try {
      return store.entry(area, key);
    } catch (_) {
      return null;
    }
  }

  Map<String, Map<String, dynamic>> _distressStoreArea(String area) {
    try {
      return store.loadArea(area);
    } catch (_) {
      return const {};
    }
  }
}
