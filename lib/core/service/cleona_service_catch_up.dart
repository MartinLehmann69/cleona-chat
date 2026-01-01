// v4_2 §8.2 "After more than 7 days", §9.5, §20.2, D-48 (owner decision 11
// of 02.10.2026) — catching up after more than 7 days: THE RETURNING DEVICE.
//
// A message lies with holders for at most 7 days and is never placed a
// second time. A device whose last collection lies further back asks every
// party for what it missed — with the reconciliation of §14.6.3
// (`reconcile_wire.dart`: the same packets, the same bounds), carried
// between the two parties of a pair as the ordinary message `MT_CATCH_UP`.
//
// THIS FILE: the stored moment, the check, the requests, and what the
// requester does with an answer. The party asked is in
// `cleona_service_catch_up_source.dart`.
//
//  * The moment is the end of the last collection that at least one holder
//    answered (`NodeCollectAnswered`, mycelium); it lies in the identity's
//    store, area [kCatchUpArea]. The check runs where such a collection ends
//    and nowhere else — never on a clock (§5.4, D-9).
//  * ONE request per party — every contact and every group pair (§9.5 "Who
//    is asked"); it covers the conversation of the pair and every group both
//    belong to. One open request per party (§20.2): a new one replaces the
//    open one and keeps the earlier moment.
//  * An answer is taken only for the open request it names. A message is
//    taken only if none with its identifier is held; the sender of every
//    taken message is the answering party itself, whatever the record says
//    (§9.5 "what it wrote itself, and only that"; §16.2: the pairwise seal
//    is what authenticates a group post).
//
// A private channel is in the scope like a group (§9.5, §13.5.4 R-1 "every
// group and channel both belong to"; S445, D-150 supplement): since S403
// every subscriber's leg of a channel post carries its own identifier
// (`UiMessage.fanoutLegs`, `sendChannelPost`), the one the subscriber holds
// it under — so the subscriber tells a missed post from one it has.
//
// NOT HERE: public channels (read from the directory's reading material,
// §16.3, nobody is a member), and a post on the shared key that went to a
// member without a leg of its own (§16.2.5) — it has no identifier the
// member holds; D-150: "older posts on the shared key stay lost".

part of 'cleona_service.dart';

/// The state area of the catching up in the identity's store.
const String kCatchUpArea = 'catch_up';

/// The entry of [kCatchUpArea] that holds the moment of the last answered
/// collection (`{'at': ms}`).
const String kCatchUpLastCollectionKey = 'last_collection';

/// The open requests of the returning device, one entry per party (§20.2
/// "catching up, open requests on the returning device: 1 per party").
const String kCatchUpOpenArea = 'catch_up_open';

/// §13.5 (D-147): the last restore request per party (`{'fetch', 'at'}`).
const String kCatchUpRestoreArea = 'catch_up_restore';

/// §13.5.2: the heads of an automatic restore answer, one entry per party.
const String kCatchUpHeadsArea = 'catch_up_heads';

/// The entry of [kCatchUpArea] that holds the moment the taken bundle was
/// placed (`{'at': ms}`) — the named moment of a restore request.
const String kCatchUpRestoreMomentKey = 'restore_moment';

/// §8.2: a collection that ends more than this long after the stored moment
/// has found an absence — the retention of the post box.
const Duration kCatchUpAfter = Duration(days: 7);

/// The kinds of message an answer carries: what a person wrote into a
/// conversation. A file is named by its record and not sent again (§9.4,
/// D-34).
const Set<UiMessageType> kCatchUpTypes = {
  UiMessageType.text,
  UiMessageType.image,
  UiMessageType.video,
  UiMessageType.gif,
  UiMessageType.voiceMessage,
  UiMessageType.file,
  // A post in a private channel (S445): only the owner and the admins write
  // one (`_handleChannelPost`), and the requester takes it only from them.
  UiMessageType.channelPost,
};

extension CleonaServiceCatchUp on CleonaService {
  /// The moment the last collection of this identity ended with an answer
  /// from at least one holder (§8.2) — `null`: none yet (a new profile), or
  /// the store is not readable.
  DateTime? get catchUpLastCollection {
    try {
      final at =
          store.loadArea(kCatchUpArea)[kCatchUpLastCollectionKey]?['at'];
      return at is int ? DateTime.fromMillisecondsSinceEpoch(at) : null;
    } catch (e) {
      _log.warn('catch-up: the moment of the last collection is not '
          'readable: $e');
      return null;
    }
  }

  /// Whether there is any open catch-up request on this device (§20.2).
  bool get catchUpHasOpenRequests {
    try {
      return store.loadArea(kCatchUpOpenArea).isNotEmpty;
    } catch (e) {
      _log.warn('catch-up: cannot read open requests: $e');
      return false;
    }
  }

  /// A collection of this identity ended, and at least one holder answered
  /// it — called by the seam (`mycelium_seam.dart`) from the node's report.
  ///
  /// §8.2: "When a collection ends and that moment lies more than 7 days
  /// back, post left for it in between may have expired uncollected, and the
  /// device asks for what it missed (§9.5)." Without a stored moment nobody
  /// is asked: a new profile has missed nothing, and a restored identity has
  /// its own way back (§13).
  ///
  /// The new moment is written AFTER the asking: a process that ends in
  /// between finds the absence again at its next collection.
  void collectionAnswered() {
    if (_disposed) return;
    // §22.8 L3: an answered collection of this identity ends a running
    // first collection — its one batch notification goes now (D-124).
    endFirstCollection();
    // §13.2.1 (D-150, E-20): a public channel of a taken-over bundle whose
    // directory entry was not held yet is subscribed again at this edge.
    if (_recoveryPublicPending.isNotEmpty) unawaited(_recoveryPublicJoin());
    final now = catchUpClock();
    final last = catchUpLastCollection;
    if (last != null && now.difference(last) > kCatchUpAfter) {
      catchUpAskedSince = last;
      final asked = _catchUpAskAll(last);
      _log.event('catch-up: the last collection lies '
          '${now.difference(last).inDays} days back — $asked '
          'part${asked == 1 ? 'y' : 'ies'} asked for what was missed since '
          'then (§9.5)');
    }
    try {
      store.putEntry(kCatchUpArea, kCatchUpLastCollectionKey,
          {'at': now.millisecondsSinceEpoch});
    } catch (e) {
      _log.warn('catch-up: the moment of this collection is not stored: $e');
    }
  }

  // ── Who is asked (§9.5) ───────────────────────────────────────────────

  /// Every party of this identity: UserID hex → the group a request to it
  /// names (`null` for a contact). "Every contact and every group pair,
  /// once": a co-member who is a contact is asked as a contact; one who is
  /// not is reached as a group pair, with a group the pair carries (§4.3,
  /// §16.2.2).
  Map<String, String?> _catchUpParties() {
    final out = <String, String?>{};
    for (final c in _contacts.values) {
      if (c.status == 'accepted') out[bytesToHex(c.nodeId)] = null;
    }
    final p = myceliumMailbox;
    if (p == null) return out;
    for (final g in _groups.values) {
      if (!g.joined || !g.members.containsKey(identity.userIdHex)) continue;
      for (final m in g.members.keys) {
        if (m == identity.userIdHex || out.containsKey(m)) continue;
        if (p.groupPairOrNull(m)?.groups.contains(g.groupIdHex) ?? false) {
          out[m] = g.groupIdHex;
        }
      }
    }
    // A private channel's group pairs too (§9.5 "every group and channel").
    for (final c in _channels.values) {
      if (c.isPublic || !c.members.containsKey(identity.userIdHex)) continue;
      for (final m in c.members.keys) {
        if (m == identity.userIdHex || out.containsKey(m)) continue;
        if (p.groupPairOrNull(m)?.groups.contains(c.channelIdHex) ?? false) {
          out[m] = c.channelIdHex;
        }
      }
    }
    return out;
  }

  /// Asks every party for what was missed since [since]. Returns how many
  /// requests were handed to the delivery layer.
  int _catchUpAskAll(DateTime since) {
    var asked = 0;
    for (final e in _catchUpParties().entries) {
      if (_catchUpAsk(e.key, since.millisecondsSinceEpoch, e.value)) asked++;
    }
    return asked;
  }

  /// The open request to [partyHex], or `null`.
  Map<String, dynamic>? _catchUpOpen(String partyHex) {
    try {
      return store.loadAreaPrefix(kCatchUpOpenArea, partyHex)[partyHex];
    } catch (e) {
      _log.warn('catch-up: open request to ${partyHex.substring(0, 8)} not '
          'readable: $e');
      return null;
    }
  }

  /// ONE request to [partyHex] (§9.5): an ordinary message that names the
  /// moment and nothing else. An open request to the same party is replaced
  /// and its EARLIER moment kept (§20.2).
  bool _catchUpAsk(String partyHex, int sinceMs, String? groupHex) {
    final open = _catchUpOpen(partyHex);
    final earlier = open?['since'];
    final since = earlier is int && earlier < sinceMs ? earlier : sinceMs;
    final fetchId = SodiumFFI().randomBytes(16);
    try {
      store.putEntry(kCatchUpOpenArea, partyHex, {
        'fetch': bytesToHex(fetchId),
        'since': since,
        'group': ?groupHex,
        'from': 0,
        'got': <int>[],
        'delivered': <String>[],
        'n': 0,
      });
    } catch (e) {
      _log.warn('catch-up: request to ${partyHex.substring(0, 8)} not '
          'stored, not sent: $e');
      return false;
    }
    _catchUpRequestSend(partyHex, fetchId, since, groupHex);
    return true;
  }

  void _catchUpRequestSend(
      String partyHex, Uint8List fetchId, int sinceMs, String? groupHex,
      {bool restore = false, List<String> convs = const []}) {
    _detachedSend(
        'MT_CATCH_UP ${restore ? 'restore request' : 'request'}',
        sendToUser(
          recipientUserId: hexToBytes(partyHex),
          messageType: proto.MessageType.MT_CATCH_UP,
          payload: reconcileEncode(catchUpRequestFrame(
            fetchId: fetchId,
            sinceMs: sinceMs,
            restore: restore,
            convIds: [for (final c in convs) c.isEmpty ? <int>[] : hexToBytes(c)],
            // §13.5.2 "The calendar": the holders are contacts; the
            // automatic request names the values, a named one does not.
            calendar: restore && groupHex == null && convs.isEmpty
                ? _calendarCopy.restoreAsks(fetchId)
                : const [],
          )),
          // The request's own identifier: its acknowledgement (§9.2) says
          // whether it reached the party ([_catchUpAskAgain]).
          messageId: fetchId,
          groupId: groupHex == null ? null : hexToBytes(groupHex),
        ));
  }

  /// §9.5: "A request that expired in the post box of a party that was
  /// itself away is sent again when a request from that party arrives, never
  /// on a clock." Called when a request from [partyHex] arrived: the own
  /// open request to it goes out once more — unless an answer to it has
  /// begun to arrive or its acknowledgement is here (then it did not expire).
  void _catchUpAskAgain(String partyHex) {
    final open = _catchUpOpen(partyHex);
    if (open == null) return;
    final fetch = open['fetch'], since = open['since'];
    if (fetch is! String || since is! int) return;
    if ((open['got'] as List?)?.isNotEmpty ?? false) return;
    if ((open['from'] as int? ?? 0) > 0) return;
    if (_myceliumDeliveryProven(fetch) ?? false) return;
    _log.event('catch-up: a request from ${partyHex.substring(0, 8)} '
        'arrived — the own request to it, not acknowledged so far, is sent '
        'again (§9.5)');
    _catchUpRequestSend(
        partyHex, hexToBytes(fetch), since, open['group'] as String?,
        restore: open['restore'] == true,
        convs: [...(open['convs'] as List? ?? const [])].cast<String>());
  }

  // ── After a recovery: the restore request (§13.5, D-147) ──────────────

  /// §13.5.1 "Who is asked": the restore request to [partyHex] — with a
  /// bundle when the contact is anchored again, after a re-contact when its
  /// answer arrives. [sinceMs] is the named moment of §9.5: the moment the
  /// bundle was placed, without a bundle the moment of the re-contact. An
  /// older 4.2 party reads only that and answers as to §9.5.
  ///
  /// [convs]: the conversations whose full history the user asks for
  /// (§13.5.2 "On request"; `''` the pair's own) — empty for the automatic
  /// request. Returns `false` when it is not sent: within
  /// [kCatchUpRestoreEvery] of the last restore request to that party
  /// (§13.5.4 — the party would refuse it), or not stored.
  bool _catchUpRestoreAsk(String partyHex, int sinceMs, String? groupHex,
      {List<String> convs = const []}) {
    final short = partyHex.substring(0, 8);
    final now = catchUpClock().millisecondsSinceEpoch;
    final last = _catchUpRestoreLast(partyHex);
    final at = last?['at'];
    if (at is int && now >= at && now - at < kCatchUpRestoreEvery.inMilliseconds) {
      _log.warn('catch-up: restore request to $short not sent — the last '
          'one is less than ${kCatchUpRestoreEvery.inMinutes} min old '
          '(§13.5.4)');
      return false;
    }
    final fetchId = SodiumFFI().randomBytes(16);
    final fetch = bytesToHex(fetchId);
    try {
      store.putEntry(kCatchUpOpenArea, partyHex, {
        'fetch': fetch,
        'since': sinceMs,
        'group': ?groupHex,
        'from': 0,
        'got': <int>[],
        'delivered': <String>[],
        'n': 0,
        'restore': true,
        'convs': convs,
      });
      store.putEntry(kCatchUpRestoreArea, partyHex, {'fetch': fetch, 'at': now});
    } catch (e) {
      _log.warn('catch-up: restore request to $short not stored, not sent: $e');
      return false;
    }
    _catchUpRequestSend(partyHex, fetchId, sinceMs, groupHex,
        restore: true, convs: convs);
    _log.event('catch-up: restore request to $short sent — '
        '${convs.isEmpty ? 'head and newest $kReconcileNewest per conversation' : 'full history of ${convs.length} conversation(s)'} '
        '(§13.5)');
    return true;
  }

  /// §13.5.2 "On request": the user asks contact [partyHex] for the full
  /// history of [convs] (`''` the pair's own conversation, else a group
  /// identifier) — or, with [convs] empty, for the automatic part again.
  /// The interface names size and way before it asks ([catchUpRestoreHeads]).
  /// `false`: not a contact, or within [kCatchUpRestoreEvery] of the last
  /// restore request to it (§13.5.4).
  bool catchUpRestoreRequest(String partyHex,
      {List<String> convs = const []}) {
    if (_contacts[partyHex]?.status != 'accepted') return false;
    return _catchUpRestoreAsk(
        partyHex, catchUpClock().millisecondsSinceEpoch, null,
        convs: convs);
  }

  /// §13.5.2: what contact [partyHex] named in its automatic restore answer
  /// — per conversation (`''` the pair's own) `count`, `bytes`, `oldest`.
  /// Empty when no answer named any.
  Map<String, Map<String, int>> catchUpRestoreHeads(String partyHex) {
    try {
      final row = store.loadAreaPrefix(kCatchUpHeadsArea, partyHex)[partyHex];
      if (row == null) return const {};
      return {
        for (final e in row.entries)
          if (e.value is Map)
            e.key: {
              for (final f in (e.value as Map).entries)
                if (f.value is int) f.key as String: f.value as int
            }
      };
    } catch (e) {
      _log.warn('catch-up: heads of ${partyHex.substring(0, 8)} not '
          'readable: $e');
      return const {};
    }
  }

  /// The last restore request to [partyHex] (`{'fetch', 'at'}`), kept after
  /// its answer is complete: a calendar copy may arrive behind the answer.
  Map<String, dynamic>? _catchUpRestoreLast(String partyHex) {
    try {
      return store.loadAreaPrefix(kCatchUpRestoreArea, partyHex)[partyHex];
    } catch (e) {
      _log.warn('catch-up: last restore request to '
          '${partyHex.substring(0, 8)} not readable: $e');
      return null;
    }
  }

  /// §13.5.1: with a bundle, the moment it was placed — written at the
  /// takeover, read when each restored contact is anchored again.
  void _catchUpRestoreMomentSet(int bundlePlacedMs) {
    try {
      store.putEntry(kCatchUpArea, kCatchUpRestoreMomentKey, {'at': bundlePlacedMs});
    } catch (e) {
      _log.warn('catch-up: the moment of the bundle is not stored: $e');
    }
  }

  /// The restored contact [hex] is back (anchored, §13.2.1): it is asked for
  /// the history (§13.5.1 "with a bundle"). [groupHex]: a restored co-member
  /// who is not a contact — asked on the group pair, naming a group or
  /// channel both belong to (D-150).
  void _catchUpRestoreAfterAnchor(String hex, {String? groupHex}) {
    int? since;
    try {
      final at = store.loadArea(kCatchUpArea)[kCatchUpRestoreMomentKey]?['at'];
      if (at is int) since = at;
    } catch (_) {}
    _catchUpRestoreAsk(
        hex, since ?? catchUpClock().millisecondsSinceEpoch, groupHex);
  }

  /// A full calendar copy handed back with a restore answer (§13.5.2) — taken
  /// only for a restore request this device made to [partyHex].
  void _catchUpCalendarReceived(String partyHex, proto.ReconcileCalendar c) {
    final fetch = bytesToHex(Uint8List.fromList(c.fetchId));
    if (_catchUpRestoreLast(partyHex)?['fetch'] != fetch) {
      _log.warn('catch-up: a calendar copy from ${partyHex.substring(0, 8)} '
          'that no restore request of this device asked for — discarded');
      return;
    }
    _calendarCopy.takeHandout(partyHex, c);
  }

  /// The heads an automatic restore answer named (§13.5.2): per conversation
  /// what the party holds there. Kept per party until the full history of a
  /// conversation is asked; `''` is the pair's own conversation.
  void _catchUpHeadsKeep(String partyHex, List<proto.ReconcileChat> heads) {
    if (heads.isEmpty) return;
    // What came already and whether the full history is here survive a
    // later answer naming the heads again.
    final before = _catchUpHeadsOf(partyHex) ?? const {};
    final out = <String, dynamic>{};
    for (final h in heads) {
      final conv =
          h.convId.isEmpty ? '' : bytesToHex(Uint8List.fromList(h.convId));
      if (_catchUpScope(partyHex, h.convId) == null) continue;
      final was = before[conv];
      out[conv] = {
        'count': h.count.toInt(),
        'bytes': h.bytes.toInt(),
        'oldest': h.oldestMs.toInt(),
        'taken': was is Map ? (was['taken'] as int? ?? 0) : 0,
        if (was is Map && was['fetched'] == true) 'fetched': true,
      };
    }
    try {
      store.putEntry(kCatchUpHeadsArea, partyHex, out);
    } catch (e) {
      _log.warn('catch-up: heads of ${partyHex.substring(0, 8)} not kept: $e');
    }
  }

  /// The heads entry of [partyHex] as a mutable map, or `null`.
  Map<String, dynamic>? _catchUpHeadsOf(String partyHex) {
    try {
      final row = store.loadAreaPrefix(kCatchUpHeadsArea, partyHex)[partyHex];
      return row == null ? null : Map<String, dynamic>.from(row);
    } catch (e) {
      _log.warn('catch-up: heads of ${partyHex.substring(0, 8)} not '
          'readable: $e');
      return null;
    }
  }

  void _catchUpHeadsWrite(String partyHex, Map<String, dynamic> row) {
    try {
      store.putEntry(kCatchUpHeadsArea, partyHex, row);
    } catch (e) {
      _log.warn('catch-up: heads of ${partyHex.substring(0, 8)} not kept: $e');
    }
  }

  /// Counts what a restore answer of [partyHex] brought per conversation —
  /// the `held` of the offer (§13.5.2).
  ///
  /// The packets of an answer may arrive in any order: a later packet can
  /// come before the first one, which carries the heads. Its count is kept
  /// all the same, in an entry that holds only `taken`; [_catchUpHeadsKeep]
  /// carries it into the head when the heads arrive (S445: until then the
  /// count of such a packet was lost, `smoke_catch_up_restore_run` "30 here"
  /// counted 20). An entry without a head names no older history
  /// (`count` 0, [_olderHistoryHeads]).
  void _catchUpHeadsTaken(String partyHex, Map<String, int> tally) {
    final row = _catchUpHeadsOf(partyHex) ?? <String, dynamic>{};
    for (final e in tally.entries) {
      final head = row[e.key];
      final h = head is Map
          ? Map<String, dynamic>.from(head)
          : <String, dynamic>{'taken': 0};
      h['taken'] = ((h['taken'] as int?) ?? 0) + e.value;
      row[e.key] = h;
    }
    _catchUpHeadsWrite(partyHex, row);
  }

  /// The full history of [convs] has come from [partyHex]: their offer goes.
  void _catchUpHeadsFetched(String partyHex, List<String> convs) {
    final row = _catchUpHeadsOf(partyHex);
    if (row == null) return;
    for (final c in convs) {
      final head = row[c];
      if (head is! Map) continue;
      row[c] = {...Map<String, dynamic>.from(head), 'fetched': true};
    }
    _catchUpHeadsWrite(partyHex, row);
    _log.event('catch-up: full history of ${convs.length} conversation(s) '
        'from ${partyHex.substring(0, 8)} is here — offer withdrawn (§13.5.2)');
    onStateChanged?.call();
  }

  /// Per conversation (`''` the pair's own, else a group identifier) the
  /// parties that still hold older history of it than came after a recovery:
  /// their head names more than was taken, the full history has not come,
  /// and no restore request to them is open (one open request per party,
  /// §13.5.4).
  Map<String, Map<String, Map<String, dynamic>>> _olderHistoryHeads() {
    final out = <String, Map<String, Map<String, dynamic>>>{};
    Map<String, Map<String, dynamic>> all;
    try {
      all = store.loadArea(kCatchUpHeadsArea);
    } catch (e) {
      _log.warn('catch-up: heads not readable: $e');
      return out;
    }
    for (final row in all.entries) {
      final partyHex = row.key;
      if (_catchUpOpen(partyHex)?['restore'] == true) continue;
      for (final h in row.value.entries) {
        final head = h.value;
        if (head is! Map || head['fetched'] == true) continue;
        if ((head['count'] as int? ?? 0) <= (head['taken'] as int? ?? 0)) {
          continue;
        }
        if (_catchUpScope(partyHex,
                h.key.isEmpty ? const <int>[] : hexToBytes(h.key)) ==
            null) {
          continue;
        }
        (out[h.key] ??= {})[partyHex] = Map<String, dynamic>.from(head);
      }
    }
    return out;
  }

  /// The moment (wall clock, ms) from which a new restore request to
  /// [partyHex] is honoured (§13.5.4: one per party in 5 minutes) — the
  /// interface greys the fetch button out until then (S445 E-13).
  int _olderHistoryAvailableAtMs(String partyHex) {
    final at = _catchUpRestoreLast(partyHex)?['at'];
    final wall = DateTime.now().millisecondsSinceEpoch;
    if (at is! int) return wall;
    final left = at +
        kCatchUpRestoreEvery.inMilliseconds -
        catchUpClock().millisecondsSinceEpoch;
    return left > 0 ? wall + left : wall;
  }

  /// §13.5.2 "On request: … the interface names size and way before it is
  /// asked": after a recovery, the older history contacts still hold, shown
  /// at the top of the chat in the form of `reconcileView['olderHistory']`
  /// (§14.6.3). The pair's own conversation per contact (`holder: contact`,
  /// `name` its display name); a group once, summed over the members that
  /// hold history of it (`holder: group`, `members` their number) — each of
  /// them is asked on its own when the user fetches (S445 E-13 „3 a“).
  List<Map<String, dynamic>> get olderHistoryAtContacts {
    final out = <Map<String, dynamic>>[];
    for (final conv in _olderHistoryHeads().entries) {
      final parties = conv.value;
      var count = 0, taken = 0, bytes = 0, availableAt = 0;
      for (final p in parties.entries) {
        count += p.value['count'] as int? ?? 0;
        taken += p.value['taken'] as int? ?? 0;
        bytes += p.value['bytes'] as int? ?? 0;
        final a = _olderHistoryAvailableAtMs(p.key);
        if (a > availableAt) availableAt = a;
      }
      final group = conv.key.isNotEmpty;
      if (!group) {
        for (final p in parties.keys) {
          out.add({
            'conversationId': p,
            'holder': 'contact',
            'name': _contacts[p]?.displayName ?? p.substring(0, 8),
            'count': parties[p]!['count'] as int? ?? 0,
            'bytes': parties[p]!['bytes'] as int? ?? 0,
            'held': parties[p]!['taken'] as int? ?? 0,
            'way': 'postBox',
            'availableAtMs': _olderHistoryAvailableAtMs(p),
            'files': 0,
            'fileBytes': 0,
            'filesHeld': 0,
            'tooLarge': 0,
          });
        }
        continue;
      }
      out.add({
        'conversationId': conv.key,
        'holder': 'group',
        'members': parties.length,
        'count': count,
        'bytes': bytes,
        'held': taken,
        'way': 'postBox',
        'availableAtMs': availableAt,
        'files': 0,
        'fileBytes': 0,
        'filesHeld': 0,
        'tooLarge': 0,
      });
    }
    return out;
  }

  /// The user's "Fetch full history" in the chat [conversationId] after a
  /// recovery (§13.5.2 "On request"): the restore request naming that
  /// conversation — to the contact for its pair's conversation, to every
  /// member that holds history of it for a group (a contact on the pair's
  /// line, any other member on the group pair). `false`: nothing is held
  /// there, or every one of them was asked less than
  /// [kCatchUpRestoreEvery] ago (§13.5.4).
  bool olderHistoryFetchFromContacts(String conversationId) {
    final heads = _olderHistoryHeads();
    final group = (_groups.containsKey(conversationId) ||
            _channels.containsKey(conversationId)) &&
        heads.containsKey(conversationId);
    final parties = group
        ? heads[conversationId]!.keys.toList()
        : [
            if (heads['']?.containsKey(conversationId) ?? false)
              conversationId
          ];
    var sent = false;
    final now = catchUpClock().millisecondsSinceEpoch;
    for (final p in parties) {
      final contact = _contacts[p]?.status == 'accepted';
      if (_catchUpRestoreAsk(p, now, group && !contact ? conversationId : null,
          convs: [group ? conversationId : ''])) {
        sent = true;
      }
    }
    if (sent) onStateChanged?.call();
    return sent;
  }

  // ── Reception (both roles) ────────────────────────────────────────────

  /// `MT_CATCH_UP` from a party: a request, a packet of an answer, or a
  /// progress report. Only from a PROVEN sender — an accepted contact, or a
  /// group pair for a group both belong to (`_myceliumInboundAccept` lets
  /// nobody else through; the trust is checked here once more).
  void _catchUpReceived(HarvestEvent event) {
    final partyHex = event.senderUserId.hex;
    if (event.senderTrust != SenderTrust.verified) {
      _log.warn('catch-up: packet from ${partyHex.substring(0, 8)} without '
          'a proven sender — discarded');
      return;
    }
    final frame = reconcileDecode(Uint8List.fromList(event.payload));
    if (frame == null) {
      _log.warn('catch-up: unreadable packet from '
          '${partyHex.substring(0, 8)} — discarded');
      return;
    }
    final groupHex = event.groupId?.hex;
    switch (frame.whichKind()) {
      case proto.ReconcileFrame_Kind.fetch:
        if (frame.fetch.kind != proto.ReconcileFetch_Kind.SINCE) {
          _log.warn('catch-up: a fetch of the kind ${frame.fetch.kind.name} '
              'from ${partyHex.substring(0, 8)} — only own devices may ask '
              'for that (§14.6.3). Discarded.');
          return;
        }
        // One own device answers a request: the one that collected it.
        if (identical(_roleOwnCopyEvent, event)) return;
        _catchUpRequestReceived(partyHex, groupHex, frame.fetch);
        // AFTER the own answer is under way: the party is back.
        _catchUpAskAgain(partyHex);
        // §16.2.5 "Catching up and restoring": the owner's answer carries
        // the current keys for that member, as at a joining.
        unawaited(_skCatchUp(partyHex));
      case proto.ReconcileFrame_Kind.deliver:
        // The device asks, the party answers the identity (§9.5, §14.2).
        if (_catchUpOpen(partyHex)?['fetch'] !=
                bytesToHex(Uint8List.fromList(frame.deliver.fetchId)) &&
            _handOn(event)) {
          _log.info('catch-up: an answer from ${partyHex.substring(0, 8)} for '
              'a request of another own device — handed on (§14.2)');
          return;
        }
        _catchUpDeliverReceived(partyHex, frame.deliver, event.harvestedAt);
      case proto.ReconcileFrame_Kind.progress:
        if (_catchUpAnswer(partyHex)?['fetch'] !=
                bytesToHex(Uint8List.fromList(frame.progress.fetchId)) &&
            _handOn(event)) {
          _log.info('catch-up: a progress report from '
              '${partyHex.substring(0, 8)} on an answer of another own device '
              '— handed on (§14.2)');
          return;
        }
        _catchUpProgressReceived(partyHex, frame.progress);
      case proto.ReconcileFrame_Kind.calendar:
        _catchUpCalendarReceived(partyHex, frame.calendar);
      default:
        _log.warn('catch-up: a ${frame.whichKind().name} packet from '
            '${partyHex.substring(0, 8)} — not part of §9.5. Discarded.');
    }
  }

  /// The conversation a record or a list entry of [partyHex] names, or
  /// `null` if it lies outside the scope of the pair (§13.5.4: "only what
  /// the pair shares"): the pair's own conversation (empty identifier, only
  /// for a contact), or a group both belong to.
  String? _catchUpScope(String partyHex, List<int> convId) {
    if (convId.isEmpty) {
      return _contacts[partyHex]?.status == 'accepted' ? partyHex : null;
    }
    final gid = bytesToHex(Uint8List.fromList(convId));
    return _catchUpSharesConversation(partyHex, gid) ? gid : null;
  }

  /// Whether [gid] is a group or a private channel this identity shares
  /// with [partyHex] (§9.5, §13.5.4 R-1: "every group and channel both
  /// belong to"). A public channel is no pair's conversation — its posts are
  /// read from the directory's reading material (§16.3), nobody is a member.
  bool _catchUpSharesConversation(String partyHex, String gid) {
    final me = identity.userIdHex;
    final g = _groups[gid];
    if (g != null) {
      return g.joined &&
          g.members.containsKey(partyHex) &&
          g.members.containsKey(me);
    }
    final c = _channels[gid];
    return c != null &&
        !c.isPublic &&
        !SystemChannels.isSystemChannel(gid) &&
        c.members.containsKey(partyHex) &&
        c.members.containsKey(me);
  }

  /// The groups and private channels this identity shares with [partyHex]
  /// (identifiers, hex) — the scope of §13.5.4 R-1 besides the pair's own
  /// conversation. Until S445 only the groups (D-150 supplement: channels
  /// come back the same way).
  List<String> _catchUpSharedGroups(String partyHex) => [
        for (final g in _groups.keys)
          if (_catchUpSharesConversation(partyHex, g)) g,
        for (final c in _channels.keys)
          if (_catchUpSharesConversation(partyHex, c)) c,
      ];

  // ── The requester: an answer arrives (§9.5 "What the requester does") ──

  void _catchUpDeliverReceived(
      String partyHex, proto.ReconcileDeliver d, DateTime arrived) {
    final open = _catchUpOpen(partyHex);
    final fetch = bytesToHex(Uint8List.fromList(d.fetchId));
    if (open == null || open['fetch'] != fetch) {
      // §13.5.4: "An answer that no own broadcast asked for is discarded".
      _log.warn('catch-up: an answer from ${partyHex.substring(0, 8)} that '
          'no open request of this device asked for — discarded');
      return;
    }
    final from = open['from'] as int? ?? 0;
    final got = [...(open['got'] as List? ?? const []).cast<int>()];
    if (d.seq < from || got.contains(d.seq)) {
      _log.debug('catch-up: packet ${d.seq} of the answer from '
          '${partyHex.substring(0, 8)} is here already — dropped');
      return;
    }
    // The answer is placed at the moment its FIRST packet arrived (§22.5.3:
    // the local arrival time, observed), and its messages in the order the
    // author gave them: a later packet of the same answer carries older
    // messages and must not be shown behind the newer ones.
    final anchor = open['arrived'] as int? ?? arrived.millisecondsSinceEpoch;
    var rank = open['n'] as int? ?? 0;
    final delivered = [...(open['delivered'] as List? ?? const []).cast<String>()];
    final party = hexToBytes(partyHex);

    if (d.held.isNotEmpty) {
      _catchUpMarkOwnDelivered(partyHex, [
        for (final id in d.held.take(kCatchUpHeldAtMost))
          bytesToHex(Uint8List.fromList(id))
      ]);
    }
    for (final id in d.deleted.take(kCatchUpDeletedAtMost)) {
      _catchUpDeletedByParty(partyHex, bytesToHex(Uint8List.fromList(id)));
    }
    _catchUpExpiredShow(partyHex, d.expired);
    final restore = open['restore'] == true;
    if (restore) _catchUpHeadsKeep(partyHex, d.heads);
    if (d.tooLarge.isNotEmpty) {
      _log.warn('catch-up: ${d.tooLarge.length} message(s) of '
          '${partyHex.substring(0, 8)} fit no packet and were not sent');
    }

    var taken = 0;
    // §13.5.2: taken per conversation of the scope (`''` the pair's own) —
    // what the offer of the full history counts as held here.
    final tally = <String, int>{};
    void count(String convId) {
      taken++;
      final k = convId == partyHex ? '' : convId;
      tally[k] = (tally[k] ?? 0) + 1;
    }

    final rang = <String, UiMessage>{};
    for (final m in d.messages) {
      final convId = _catchUpScope(partyHex, m.convId);
      if (convId == null || m.id.length != 16) {
        _log.warn('catch-up: a record of ${partyHex.substring(0, 8)} outside '
            'the scope of the pair — not taken');
        continue;
      }
      final idHex = bytesToHex(Uint8List.fromList(m.id));
      final isChannel = _channels.containsKey(convId);
      final isGroup = convId != partyHex && !isChannel;
      // A post in a channel is written by its owner and admins only
      // (`_handleChannelPost`): a record of another member is not taken —
      // the requester's own post excepted, which it wrote as owner or admin.
      final ownRecord = m.sender.isNotEmpty &&
          bytesToHex(Uint8List.fromList(m.sender)) == identity.userIdHex;
      if (isChannel && !ownRecord) {
        final role = _channels[convId]!.members[partyHex]?.role;
        if (role != 'owner' && role != 'admin') {
          _log.warn('catch-up: a channel record of ${partyHex.substring(0, 8)}, '
              'who is no owner or admin of it here — not taken');
          continue;
        }
      }
      // §13.5.2 "Whose messages": in a restore the party also sends what
      // the recovering user wrote — shown as its own, sent and `delivered`,
      // never as received. Only the record that names this identity as its
      // sender, and only in an answer to a restore request.
      if (restore &&
          m.sender.isNotEmpty &&
          bytesToHex(Uint8List.fromList(m.sender)) == identity.userIdHex) {
        if (_catchUpHolds(convId, idHex) ||
            _catchUpHoldsOwnPost(convId, m)) {
          continue;
        }
        final own = _catchUpMessageFrom(
            m, idHex, convId, partyHex, _catchUpPlace(convId, anchor - rank, restore),
            own: true);
        rank++;
        if (own == null) continue;
        if (_addMessageToConversation(convId, own,
            isGroup: isGroup, isChannel: isChannel)) {
          count(convId);
        }
        continue;
      }
      // §16.2.3: the report follows the same choice as a delivery receipt.
      final discloses = !_withholdsDeliveryStatusTo(
          party, isGroup ? hexToBytes(convId) : const <int>[]);
      if (_catchUpHolds(convId, idHex)) {
        _catchUpEditTake(convId, idHex, m, partyHex);
        if (discloses) delivered.add(idHex);
        continue;
      }
      final msg = _catchUpMessageFrom(m, idHex, convId, partyHex,
          _catchUpPlace(convId, anchor - rank, restore));
      rank++;
      if (msg == null) continue;
      if (!_addMessageToConversation(convId, msg,
          isGroup: isGroup, isChannel: isChannel)) {
        continue; // a deletion mark holds it back (§21.5.2)
      }
      count(convId);
      if (discloses) delivered.add(idHex);
      rang.putIfAbsent(convId, () => msg);
    }
    catchUpTaken += taken;
    if (restore && tally.isNotEmpty) _catchUpHeadsTaken(partyHex, tally);
    // One sound per conversation and packet, as for a message that arrives.
    for (final e in rang.entries) {
      if (_shouldSuppressNotification(e.key)) continue;
      _signalNotification(
          soundName: conversations[e.key]?.notificationSoundName);
      _postAndroidNotification(
          _contacts[partyHex]?.displayName ?? partyHex.substring(0, 8),
          e.value.text.length > 100
              ? '${e.value.text.substring(0, 100)}...'
              : e.value.text,
          e.key);
      _lastNotifiedAt[e.key] = DateTime.now();
    }

    got.add(d.seq);
    var end = open['end'] as int?;
    var complete = open['complete'] == true;
    if (d.roundEnd) {
      end = d.seq;
      complete = d.complete;
    }
    _log.event('catch-up: packet ${d.seq} of the answer from '
        '${partyHex.substring(0, 8)}: $taken message(s) taken, '
        '${d.messages.length - taken} held already or not taken, '
        '${d.held.length} own named as held, ${d.deleted.length} deleted'
        '${d.roundEnd ? (d.complete ? ' — last packet' : ' — end of a round') : ''}');

    // The round is here when every packet up to its end is: only then the
    // report goes out, and with it the next round may come (§20.2).
    final roundHere =
        end != null && [for (var s = from; s <= end; s++) s].every(got.contains);
    if (!roundHere) {
      _catchUpOpenWrite(partyHex, open, {
        'got': got,
        'delivered': delivered,
        'n': rank,
        'arrived': anchor,
        'end': ?end,
        'complete': complete,
      });
      return;
    }
    _catchUpProgressSend(partyHex, fetch, end + 1, delivered,
        open['group'] as String?);
    if (complete) {
      try {
        store.removeEntry(kCatchUpOpenArea, partyHex);
      } catch (e) {
        _log.warn('catch-up: closed request not removed: $e');
      }
      _log.event('catch-up: the answer from ${partyHex.substring(0, 8)} is '
          'complete — $rank message(s) taken in all');
      // §13.5.2 "On request": the full history asked is here — its offer goes.
      final asked = [...(open['convs'] as List? ?? const [])].cast<String>();
      if (restore && asked.isNotEmpty) _catchUpHeadsFetched(partyHex, asked);
    } else {
      _catchUpOpenWrite(partyHex, open, {
        'from': end + 1,
        'got': <int>[],
        'delivered': <String>[],
        'n': rank,
        'arrived': anchor,
        'end': null,
        'complete': false,
      });
    }
  }

  void _catchUpOpenWrite(String partyHex, Map<String, dynamic> open,
      Map<String, dynamic> changes) {
    try {
      store.putEntry(kCatchUpOpenArea, partyHex, {...open, ...changes});
    } catch (e) {
      _log.warn('catch-up: open request to ${partyHex.substring(0, 8)} not '
          'written: $e');
    }
  }

  /// The progress report (§9.5 "reports the messages as delivered", §20.2):
  /// [received] packets are here without a gap. The identifiers go in
  /// packets of their own where they do not fit one; only the last carries
  /// [received].
  void _catchUpProgressSend(String partyHex, String fetch, int received,
      List<String> delivered, String? groupHex) {
    final ids = [for (final h in delivered) hexToBytes(h)];
    final parts = <List<Uint8List>>[];
    for (var i = 0; i < ids.length; i += kReconcileFetchIdsAtMost) {
      parts.add(ids.sublist(
          i,
          i + kReconcileFetchIdsAtMost < ids.length
              ? i + kReconcileFetchIdsAtMost
              : ids.length));
    }
    if (parts.isEmpty) parts.add(const []);
    for (var k = 0; k < parts.length; k++) {
      _detachedSend(
          'MT_CATCH_UP progress',
          sendToUser(
            recipientUserId: hexToBytes(partyHex),
            messageType: proto.MessageType.MT_CATCH_UP,
            payload: reconcileEncode(catchUpProgressFrame(
                fetchId: hexToBytes(fetch),
                received: k == parts.length - 1 ? received : 0,
                delivered: parts[k])),
            groupId: groupHex == null ? null : hexToBytes(groupHex),
          ));
    }
  }

  /// Whether this device holds a message [idHex] in [convId].
  bool _catchUpHolds(String convId, String idHex) {
    final conv = conversations[convId];
    if (conv == null) return false;
    ensureLoaded(convId);
    return conv.messages.any((m) => m.id == idHex);
  }

  /// §9.5 (owner decision F-C b, 08.10.2026): a record of a message this
  /// device already holds replaces its text when the record was edited
  /// later than the held copy — an edit that lapsed in the post box comes
  /// with the answer. Only a message the answering party wrote, never one
  /// this device sent; an older or equal edit time changes nothing.
  /// Returns whether the text was replaced.
  bool _catchUpEditTake(String convId, String idHex, proto.ReconcileMessage m,
      String partyHex) {
    final conv = conversations[convId];
    if (conv == null) return false;
    ensureLoaded(convId);
    UiMessage? held;
    for (final x in conv.messages) {
      if (x.id == idHex) {
        held = x;
        break;
      }
    }
    if (held == null || held.isOutgoing || held.senderNodeIdHex != partyHex) {
      return false;
    }
    int? editedMs;
    if (m.extraJson.isNotEmpty) {
      try {
        final j = jsonDecode(utf8.decode(m.extraJson));
        if (j is Map<String, dynamic> && j['editedAt'] is int) {
          editedMs = j['editedAt'] as int;
        }
      } catch (_) {
        // Unreadable rarer fields: no edit time, nothing replaced.
      }
    }
    if (editedMs == null ||
        editedMs <= (held.editedAt?.millisecondsSinceEpoch ?? 0)) {
      return false;
    }
    held
      ..text = m.text
      ..editedAt = DateTime.fromMillisecondsSinceEpoch(editedMs);
    persistMessage(convId, held);
    onStateChanged?.call();
    _log.event('catch-up: the edit of ${idHex.substring(0, 8)} by '
        '${partyHex.substring(0, 8)} came with the answer — text replaced');
    return true;
  }

  /// Where a taken record is shown: at [atMs] — the arrival of the answer,
  /// less its rank (§22.5.3). In a restore (§13.5.2) the records are the
  /// history BEFORE what the conversation holds — the newest 10 first, the
  /// rest on request, newest first — so each goes just below the oldest
  /// message held there, never below what came later.
  DateTime _catchUpPlace(String convId, int atMs, bool restore) {
    if (restore) {
      final conv = conversations[convId];
      if (conv != null) {
        ensureLoaded(convId);
        var oldest = atMs;
        for (final x in conv.messages) {
          final t = x.timestamp.millisecondsSinceEpoch;
          if (t < oldest) oldest = t;
        }
        if (oldest <= atMs) return DateTime.fromMillisecondsSinceEpoch(oldest - 1);
      }
    }
    return DateTime.fromMillisecondsSinceEpoch(atMs);
  }

  /// §13.5.2: whether [convId] — a group — holds the own post a restore
  /// record names already: every member that answers sends it under the
  /// identifier of ITS leg, so the post is one by its post identifier.
  bool _catchUpHoldsOwnPost(String convId, proto.ReconcileMessage m) {
    if ((!_groups.containsKey(convId) && !_channels.containsKey(convId)) ||
        m.extraJson.isEmpty) {
      return false;
    }
    String? postId;
    try {
      final j = jsonDecode(utf8.decode(m.extraJson));
      if (j is Map<String, dynamic> && j['postId'] is String) {
        postId = j['postId'] as String;
      }
    } catch (_) {
      // Unreadable rarer fields: no post identifier to compare.
    }
    if (postId == null) return false;
    final conv = conversations[convId];
    if (conv == null) return false;
    ensureLoaded(convId);
    return conv.messages.any((x) => x.isOutgoing && x.postId == postId);
  }

  /// The message a record of [partyHex] becomes on this device — its sender
  /// is the answering party, its time the arrival of the answer. `null` for
  /// a record this build does not take.
  ///
  /// [own] (§13.5.2, restore only): a message of this identity the party
  /// held — shown as sent by this identity and `delivered`, never as
  /// received.
  UiMessage? _catchUpMessageFrom(proto.ReconcileMessage m, String idHex,
      String convId, String partyHex, DateTime at, {bool own = false}) {
    final type = UiMessageType.fromInt(m.type);
    if (!kCatchUpTypes.contains(type) || type.wireValue != m.type) {
      _log.warn('catch-up: a record of the kind ${m.type} from '
          '${partyHex.substring(0, 8)} — not taken');
      return null;
    }
    Map<String, dynamic> extra = const {};
    if (m.extraJson.isNotEmpty) {
      try {
        final j = jsonDecode(utf8.decode(m.extraJson));
        if (j is Map<String, dynamic>) extra = j;
      } catch (_) {
        // Unreadable: the record is taken without its rarer fields.
      }
    }
    String? text(String k) => extra[k] is String ? extra[k] as String : null;
    final isFile = type != UiMessageType.text;
    final msg = UiMessage(
      id: idHex,
      conversationId: convId,
      senderNodeIdHex: own ? identity.userIdHex : partyHex,
      text: m.text,
      // §22.5.3: display and sorting rely on the local arrival time only.
      timestamp: at,
      type: type,
      status: MessageStatus.delivered,
      isOutgoing: own,
      editedAt: extra['editedAt'] is int
          ? DateTime.fromMillisecondsSinceEpoch(extra['editedAt'] as int)
          : null,
      forwardedFrom: text('forwardedFrom'),
      postId: convId == partyHex ? null : text('postId'),
      linkPreviewUrl: text('linkPreviewUrl'),
      linkPreviewTitle: text('linkPreviewTitle'),
      linkPreviewDescription: text('linkPreviewDescription'),
      linkPreviewSiteName: text('linkPreviewSiteName'),
      linkPreviewThumbnailBase64: text('linkPreviewThumbnailBase64'),
      transcriptText: text('transcriptText'),
      transcriptLanguage: text('transcriptLanguage'),
      mimeType: isFile ? text('mimeType') : null,
      filename: isFile ? text('filename') : null,
      fileSize: isFile && extra['fileSize'] is int
          ? extra['fileSize'] as int
          : null,
      // §9.4, D-34: "A file is named by its record and not sent again" — the
      // record says what was sent, and that it can no longer be collected.
      mediaState: isFile ? MediaDownloadState.failed : MediaDownloadState.none,
      failureReason: isFile ? FailureReason.holdersGone : null,
    );
    final quoted = text('replyToMessageId');
    if (quoted != null &&
        CleonaService._isWireCapableMessageIdentifier(quoted)) {
      // §16.2: a quote names the post identifier in a group; the message
      // keeps the identifier the quoted one has HERE.
      final orig = _referredMessage(convId, quoted);
      msg
        ..replyToMessageId = orig?.id ?? quoted
        ..replyToText = text('replyToText') ??
            (orig == null
                ? null
                : (orig.text.length > 200
                    ? orig.text.substring(0, 200)
                    : orig.text))
        ..replyToSender = orig == null
            ? null
            : (_contacts[orig.senderNodeIdHex]?.displayName ??
                (orig.senderNodeIdHex.length >= 8
                    ? orig.senderNodeIdHex.substring(0, 8)
                    : null));
    }
    return msg;
  }

  /// §9.5, §21.5.3 (F5 = C): "For each conversation in that scope it also
  /// names the number of its messages from that time that expired there
  /// unacknowledged — the number, nothing of their content — and the
  /// requester shows it once in that conversation." One system line per
  /// conversation, translated by the interface
  /// ([kNoticeExpiredBeforeRead]). "Once": the packet that carries the
  /// counts is taken once ([_catchUpDeliverReceived] drops its copy).
  void _catchUpExpiredShow(
      String partyHex, List<proto.ReconcileExpired> expired) {
    for (final e in expired.take(kCatchUpExpiredAtMost)) {
      if (e.count <= 0) continue;
      final convId = _catchUpScope(partyHex, e.convId);
      if (convId == null) continue;
      final isGroup = convId != partyHex;
      _addSystemMessage(
          convId, noticeWithCount(kNoticeExpiredBeforeRead, e.count),
          // The types the other system lines of a conversation carry.
          type: isGroup ? UiMessageType.groupInvite : UiMessageType.identityDeleted,
          isGroup: isGroup);
      _log.event('catch-up: ${partyHex.substring(0, 8)} names ${e.count} '
          'message(s) that expired before they arrived here');
    }
  }

  /// §9.5: a message of [partyHex] it deleted while this device was away.
  /// Only the author deletes (§21.5.1): a held message of somebody else
  /// under that identifier stays; one not held gets the mark that keeps a
  /// late copy out, naming who asked.
  void _catchUpDeletedByParty(String partyHex, String idHex) {
    for (final convId in [
      if (_contacts[partyHex]?.status == 'accepted') partyHex,
      ..._catchUpSharedGroups(partyHex),
    ]) {
      final conv = conversations[convId];
      if (conv == null) continue;
      ensureLoaded(convId);
      final held = conv.messages.where((m) => m.id == idHex).firstOrNull;
      if (held == null) continue;
      if (held.isOutgoing || held.senderNodeIdHex != partyHex) {
        _log.warn('catch-up: ${partyHex.substring(0, 8)} names a message as '
            'deleted that is not its own — it stays');
        return;
      }
      _eraseMessageLocally(convId, held);
      _saveConversations();
      onStateChanged?.call();
      return;
    }
    _markDeleted(idHex, byHex: partyHex);
  }

  /// Own messages to [partyHex] it holds become `delivered` (§9.5 "Its own
  /// messages the answer names as held become `delivered`"; on the answering
  /// side: the messages the requester reports). [idsHex] are the identifiers
  /// the party holds them under: the message identifier 1:1, the identifier
  /// of the party's leg in a group (§16.2).
  ///
  /// The party named them in a packet sealed to this identity (§4.3) — the
  /// same proof a delivery receipt carries (§9.2). A message closed as
  /// `failed` after 14 days without a way becomes `delivered` too (§9.3); one
  /// the user has sent again is no longer in the conversation and is not
  /// found.
  void _catchUpMarkOwnDelivered(String partyHex, List<String> idsHex) {
    if (idsHex.isEmpty) return;
    final ids = idsHex.toSet();
    var changed = 0;
    final closed = <String>{};
    final direct = conversations[partyHex];
    if (direct != null && _contacts[partyHex]?.status == 'accepted') {
      ensureLoaded(partyHex);
      for (final msg in direct.messages) {
        if (!msg.isOutgoing || !ids.contains(msg.id)) continue;
        closed.add(msg.id);
        if (!msg.status.canTransitionTo(MessageStatus.delivered)) continue;
        msg
          ..status = MessageStatus.delivered
          ..failureReason = null
          ..failureDetail = null;
        persistMessage(partyHex, msg);
        changed++;
      }
    }
    for (final gid in _catchUpSharedGroups(partyHex)) {
      // A channel post carries no receipt and never reaches `delivered`
      // (§14.7.4 "Channels", `sendChannelPost`) — a catching up does not
      // change that.
      if (!_groups.containsKey(gid)) continue;
      final conv = conversations[gid];
      if (conv == null) continue;
      ensureLoaded(gid);
      for (final msg in conv.messages) {
        final leg = msg.fanoutLegs[partyHex];
        if (!msg.isOutgoing || leg == null || !ids.contains(leg)) continue;
        closed.add(leg);
        if (!msg.deliveredBy.add(partyHex)) continue;
        msg.withheldBy.remove(partyHex);
        // The display over ALL legs, by the one rule (S410 finding 8): a
        // `failed` message whose failed leg is now held rises — to
        // `delivered` once every leg is receipted, else to the weakest leg.
        _applyOutgoingLegStatus(msg, msg.fanoutLegs.values.toList());
        if (msg.status != MessageStatus.failed) {
          msg
            ..failureReason = null
            ..failureDetail = null;
        }
        persistMessage(gid, msg);
        changed++;
      }
    }
    _catchUpHistoryClose(partyHex, closed);
    if (changed > 0) {
      _saveConversations();
      onStateChanged?.call();
    }
  }

  /// The delivery layer learns that [wireIdsHex] reached [partyHex]: the
  /// open entry of each in the history with that party becomes `delivered`,
  /// so that no edge sends it again (§9.3). Only the message itself — an
  /// edit or a deletion under the same identifier stays open until its own
  /// acknowledgement comes.
  void _catchUpHistoryClose(String partyHex, Set<String> wireIdsHex) {
    final p = myceliumMailbox;
    if (p == null || wireIdsHex.isEmpty) return;
    final address = p.contactOrNull(partyHex)?.address ??
        p.groupPairOrNull(partyHex)?.address;
    if (address == null) return;
    try {
      final history = p.historyFor(address);
      for (final e in history.entries.toList()) {
        if (!e.outgoing || !e.open || e.content.isEmpty) continue;
        final proto.ApplicationFrame frame;
        try {
          frame = proto.ApplicationFrame.fromBuffer(e.content);
        } catch (_) {
          continue;
        }
        if (!_kCatchUpMessageKinds.contains(frame.messageType)) continue;
        final idHex = bytesToHex(Uint8List.fromList(frame.messageId));
        if (!wireIdsHex.contains(idHex)) continue;
        history.stateChange(e.identifier, mycelium.DeliveryState.delivered);
        _myceliumAcknowledged.add(idHex);
      }
      while (_myceliumAcknowledged.length > _kMyceliumOutboundsMax) {
        _myceliumAcknowledged.remove(_myceliumAcknowledged.first);
      }
    } catch (e) {
      _log.warn('catch-up: history with ${partyHex.substring(0, 8)} not '
          'closed: $e');
    }
  }
}

/// The kinds of frame that ARE a message of [kCatchUpTypes] — what an entry
/// of the delivery history must carry to be closed by a catching up.
const Set<proto.MessageType> _kCatchUpMessageKinds = {
  proto.MessageType.MT_TEXT,
  proto.MessageType.MT_REPLY,
  proto.MessageType.MT_MEDIA_INLINE,
  proto.MessageType.MT_MEDIA_ANNOUNCE,
  proto.MessageType.MT_VOICE_MESSAGE,
};
