// S437 N-10 (owner S436 E-9 "D-1-A C", S437 E-4/E-5) — a received file
// whose collection failed is asked for again; it grew out of the one
// exception of D-34 for images (S407 A2), and its file keeps that name.
//
// Owner S436 E-9 (verbatim in `mycelium/berichte/S436-ENTSCHEIDE.md`): when
// a transfer fails, ask again or fetch the fragments elsewhere in the
// network; if it fails a second time, show a button to ask again by hand.
// Every piece lies once with one holder
// (§9.4 "Each fragment is placed once"), and the collector already asks
// every named holder in rounds and at every edge (`bulk_collect.dart`):
// the one further source is the sender.
//
// RECIPIENT, FIRST FAILURE. Where the collection of ANY file ends without
// its object — incomplete, or every holder "nothing here" — the recipient
// asks the sender once by itself for the stripes not on its disk (the
// failed collection leaves what it opened there, S407-N4). Not after
// `TTL_media` (the sender's entry is gone as well), not when displaced or
// abandoned, not when every stripe is there (assembly or checksum failed).
// No timer: the request goes where the collection ended, through the
// delivery ladder (§3.4); the entry stays, the bubble keeps `downloading`.
//
// RECIPIENT, A HOLDER THAT DOES NOT ANSWER (S469 L4-15, owner "F5=a"). The
// same one request goes out where the collection stands still: every holder
// that answers closed its pass without a new stripe, the others' addresses
// failed (§11.3a). The collection stays open, so a returning holder still
// counts; neither the limit nor the sender's abort in answer to the request
// ends it, and the file is `failed` only when the collection ends.
//
// RECIPIENT, SECOND FAILURE. The collection from the merged holder list
// fails again, or no answer came within [CleonaService.askAgainWait] plus
// the time the sender needs at `R_bulk` (§9.4) for the asked stripes: the
// file is `failed` with its reason at both ends (`MT_MEDIA_ABORT`, §9.4
// "Reasons"), and the bubble shows "request again"
// ([UiMessage.requestAgain]). The entry and the opened stripes stay. Each
// tap (`acceptMediaDownload`) sends exactly one request; nothing is asked
// without a tap. The limit is the application's (§9.3): it ends the
// display of a request nobody answered — a sender of 4.2.9 or older stays
// silent to a second request; no clock asks, and the second failure sends
// only its `MT_MEDIA_ABORT`. A holder list that arrives after the limit is
// still collected (the entry stays).
//
// WIRE (unchanged since S407). `MT_MEDIA_REQUEST` = tag 16 ‖ count u32 ‖
// count × stripe u32.
//
// SENDER. Every request of a party of the transfer, counted
// ([kAskedKey] in its sent entry): when the object still lies where the
// transfer took it, checked against its SHA-256, a lane 3 record with
// `only` = the asked stripes and `onlyTo` = the asking party —
// `_laneThree` places them and hands `MT_MEDIA_HOLDERS` to that party
// alone. While a placement for the message runs, its holder list answers
// where it goes to the asking party and covers the asked stripes
// ([_placementAnswers]). Every other request — in a group typically the one
// of a second member — is kept in the sent entry ([kAskWaitingKey]) and
// served when that placement ends, all that wait in one placement; after a
// restart at the attach, behind the resumed placement. No clock. A file
// streamed to the end is answered the same way: another own device of the
// recipient may ask for it (§9.4, `cleona_service_file_copy.dart`).
// The object gone (or a voice message, whose own copy went with its
// record): `MT_MEDIA_ABORT` `senderGaveUp`. A tag it no longer knows, from
// a contact: the same abort.
//
// RECIPIENT, AGAIN. The new holder list names the holders of the asked
// stripes; the earlier ones still hold the rest, so both lists are merged
// ([_fileHoldersMerged]) and the collection starts anew.
//
// OLDER SENDERS (4.2.8/4.2.9, as S436 E-9 decided for S394-7: no
// capability bit; they answer only what they know): the first request
// places the lost stripes of an image once; for any other file they answer
// `senderGaveUp`; a second request they ignore — the limit above then
// offers the tap again.
part of 'cleona_service.dart';

/// Key in the recipient's lane 2/3 entry: the stripes it named when its
/// stream gave up (S407 M-2) — exactly those the sender placed.
const String kStreamGaveUpKey = 'gaveUp';

/// Key in the entries of both ends, written by 4.2.9 and older: the one
/// D-34 request for this tag happened. Read as one request ([askedCount]).
const String kImageAgainKey = 'again';

/// Key in the entries of both ends: how many requests were made for this
/// tag (S437 N-10).
const String kAskedKey = 'asked';

/// Key in the recipient's entry: when the last request went out (ms since
/// epoch) — gone once the file waits for a tap.
const String kAskedAtKey = 'askedAt';

/// Key in the recipient's entry: the file failed a second time and waits
/// for the user's tap.
const String kAskManualKey = 'manual';

/// Key in the recipient's entry: the request went out while the collection
/// stood open ([CleonaServiceImageAgain.bulkCollectionStalled]) and is not
/// answered yet; the value is the end of its limit (ms since epoch). Gone
/// with the holder list, the sender's abort or the end of the limit.
const String kAskOpenUntilKey = 'askOpenUntil';

/// Key in the sender's entry: the requests not served yet, party -> the
/// stripes its requests name (S469 RCA22-2). Gone once their
/// placement has its record. 4.2.10 and older carry the key along unread.
const String kAskWaitingKey = 'askWaiting';

/// Requests made for the entry [e]; an entry of 4.2.9 counts its one.
int askedCount(Map<String, dynamic> e) =>
    (e[kAskedKey] as int?) ?? (e[kImageAgainKey] == true ? 1 : 0);

/// `MT_MEDIA_REQUEST` of [tagHex] naming [stripes].
Uint8List imageAgainPack(String tagHex, List<int> stripes) {
  final b = Uint8List(kTagLength + 4 + 4 * stripes.length)
    ..setRange(0, kTagLength, hexToBytes(tagHex));
  final d = ByteData.sublistView(b)
    ..setUint32(kTagLength, stripes.length, Endian.big);
  for (var i = 0; i < stripes.length; i++) {
    d.setUint32(kTagLength + 4 + 4 * i, stripes[i], Endian.big);
  }
  return b;
}

/// The tag and stripes of a request; `null` for a payload of another
/// shape.
(String, List<int>)? imageAgainRead(Uint8List b) {
  if (b.length < kTagLength + 4) return null;
  final d = ByteData.sublistView(b);
  final count = d.getUint32(kTagLength, Endian.big);
  if (count == 0 || b.length != kTagLength + 4 + 4 * count) return null;
  return (
    bytesToHex(Uint8List.sublistView(b, 0, kTagLength)),
    [for (var i = 0; i < count; i++) d.getUint32(kTagLength + 4 + 4 * i, Endian.big)],
  );
}

/// Whether a collection that ended with [why] may be asked for again: not
/// after `TTL_media`, not displaced, not abandoned.
bool askAgainFits(String why) =>
    !why.startsWith('expired') &&
    !why.startsWith('displaced') &&
    !why.startsWith('abandoned');

extension CleonaServiceImageAgain on CleonaService {
  /// At the recipient: asks the sender of [key] for the stripes not on
  /// disk. Without [tap] — where the collection ended ([why]) — only the
  /// first time; with [tap] only for a file that waits for it. `true` when
  /// the request went out: the entry stays and the file waits. [open]: the
  /// collection did not end, it stands still ([bulkCollectionStalled]).
  bool _fileAskAgain(String key, Map<String, dynamic> e, String why,
      {bool tap = false, bool open = false}) {
    // §9.4: a mirror asks on a tap only, and only a sender that answers.
    if (_isCopy(e) && !(tap && _copyMayAsk(e))) return false;
    if (tap ? e[kAskManualKey] != true : askedCount(e) > 0) return false;
    if (!tap && !askAgainFits(why)) return false;
    final a = bulkAnnounceUnpack(hexToBytes(e['announce'] as String));
    final p = myceliumMailbox;
    if (a == null || p == null) return false;
    final total = mycelium.stripeNumber(a.length);
    final held = p.bulkCollector.held(hexToBytes(key));
    // The stripes still missing, and only those (selective, like `0x54`).
    final lost = [
      for (var s = 0; s < total; s++)
        if (!held.contains(s)) s,
    ];
    final from = e['from'] as String;
    final c = _contacts[from];
    final group = e['group'] as String?;
    if (lost.isEmpty || (c == null && group == null)) return false;
    // Over a group pair only to a sender that reads the request there: one
    // that has shown the bit of private doors. 4.2.10 and older drop it.
    if (c == null && capabilitiesOf(from) & kCapPrivateDoor == 0) return false;
    final at = DateTime.now().millisecondsSinceEpoch;
    final n = askedCount(e) + 1;
    final limit = _askAgainLimit(lost.length);
    e
      ..[kAskedKey] = n
      ..[kAskedAtKey] = at
      ..remove(kAskManualKey)
      ..remove(kAskOpenUntilKey)
      ..remove(kImageAgainKey);
    if (open) e[kAskOpenUntilKey] = at + limit.inMilliseconds;
    _bulkIncomingPut(key, e);
    final msgId = e['msg'] as String;
    final msg = _bulkMessage(e['conv'] as String, msgId);
    if (tap && msg != null) {
      msg
        ..mediaState = MediaDownloadState.downloading
        ..failureReason = null
        ..failureDetail = null
        ..requestAgain = false;
      persistMessage(msg.conversationId, msg);
      onStateChanged?.call();
    }
    _log.info('[E2E media-ask-again] msgId=${msgId.substring(0, 8)} '
        'request $n${tap ? ' (tap)' : ''}: ${lost.length} of $total stripes '
        '— ${tap ? 'asked by the user' : why}');
    unawaited(sendToUser(
      recipientUserId: c?.nodeId ?? hexToBytes(from),
      messageType: proto.MessageType.MT_MEDIA_REQUEST,
      payload: imageAgainPack(key, lost),
      // A co-member who is no contact: over the group pair (B-3, D-36),
      // like the abort.
      groupId: c == null ? hexToBytes(group!) : null,
    ).then((ok) {
      if (ok) return;
      _log.warn('[E2E media-ask-again] msgId=${msgId.substring(0, 8)} '
          'not handed to the delivery layer');
      if (_collectionOpen(key)) {
        // Nothing left this device: the collection goes on, and the one
        // request is still to be made (§9.3).
        final e = _bulkIncoming[key];
        if (e == null || e[kAskedAtKey] != at) return;
        e
          ..[kAskedKey] = n - 1
          ..remove(kAskedAtKey)
          ..remove(kAskOpenUntilKey);
        _bulkIncomingPut(key, e);
        return;
      }
      bulkCollectionFailed(
          hexToBytes(key),
          'incomplete (${held.length} of $total stripes) — the request was '
          'not handed to the delivery layer');
    }));
    // The application's limit (§9.3): no clock asks; passing it is the
    // second failure ([_fileAskUnanswered]).
    askAgainLimitStart(limit, () => _fileAskUnanswered(key, at, total, limit));
    return true;
  }

  /// How long a request for [stripes] stripes waits for its answer (§9.3).
  Duration _askAgainLimit(int stripes) =>
      askAgainWait +
      Duration(
          milliseconds: stripes * mycelium.kPiecesPerStripe * 1000 ~/ kRBulk);

  /// Whether the collection of [key] is open in the delivery layer.
  bool _collectionOpen(String key) =>
      !_disposed &&
      myceliumMailbox?.bulkCollector.status(hexToBytes(key)) != null;

  /// The collection of [tag] stands still because a holder does not answer,
  /// and the others brought no new stripe (§9.4, `BulkCollector`): the
  /// sender is asked once, as after a failed collection — the collection
  /// stays open, and what a returning holder hands out counts as well.
  void bulkCollectionStalled(Uint8List tag, String why) {
    final key = tagHex(tag);
    final e = _bulkIncoming[key];
    // An attachment bundle of the initial reconciliation (S422) comes from an
    // own device, which answers no such request: it waits for the holders.
    if (e == null || _disposed || e['reconcile'] == true) return;
    _fileAskAgain(key, e, why, open: true);
  }

  /// The collection of [key] ended ([why]) while the answer to the request
  /// it made when it stood still may still come: the file waits for the rest
  /// of the limit, like one whose collection ended before the request.
  bool _fileAskPending(String key, Map<String, dynamic> e, String why) {
    final at = e[kAskedAtKey] as int?, until = e[kAskOpenUntilKey] as int?;
    final a = bulkAnnounceUnpack(hexToBytes(e['announce'] as String));
    if (at == null || until == null || a == null || !askAgainFits(why)) {
      return false;
    }
    final left = until - DateTime.now().millisecondsSinceEpoch;
    if (left <= 0) return false;
    _log.info('[E2E media-ask-again] msgId='
        '${(e['msg'] as String).substring(0, 8)}: the collection ended '
        '($why), the answer to the request is awaited for ${left ~/ 1000} s');
    // Started anew for the rest: a restart takes the first one along. Where
    // both run, the second finds the file decided ([kAskedAtKey]).
    askAgainLimitStart(
        Duration(milliseconds: left),
        () => _fileAskUnanswered(key, at, mycelium.stripeNumber(a.length),
            Duration(milliseconds: until - at)));
    return true;
  }

  /// `MT_MEDIA_ABORT` from the sender of [key] while its collection is open
  /// and the sender was asked: the answer to that request. It does not end
  /// the collection (§9.3) — a holder that returns may still complete the
  /// file; if none does, the file is `failed` when the collection ends.
  /// `false`: the file ends now, as after every other abort.
  bool _fileAskGivenUp(
      String key, Map<String, dynamic> e, FailureReason reason) {
    if (askedCount(e) == 0 || !_collectionOpen(key)) return false;
    e.remove(kAskOpenUntilKey);
    _bulkIncomingPut(key, e);
    _log.info('[E2E media-ask-again] msgId='
        '${(e['msg'] as String).substring(0, 8)}: the sender cannot help '
        '(${reason.wireName}) — the collection stays open');
    return true;
  }

  /// The limit of the request of [key] made at [at] passed: neither a
  /// holder list (a collection would be open) nor an abort (the entry would
  /// be gone) came. The file fails as a second time — but a collection that
  /// stands open because a holder does not answer goes on (§9.3).
  void _fileAskUnanswered(String key, int at, int total, Duration limit) {
    if (_disposed) return;
    final e = _bulkIncoming[key];
    if (e == null || e[kAskedAtKey] != at) return;
    if (e.remove(kAskOpenUntilKey) != null) _bulkIncomingPut(key, e);
    final tag = hexToBytes(key);
    final p = myceliumMailbox;
    if (p == null || p.bulkCollector.status(tag) != null) return;
    final held = p.bulkCollector.held(tag).length;
    _log.info('[E2E media-ask-again] msgId='
        '${(e['msg'] as String).substring(0, 8)}: no answer within '
        '${limit.inSeconds} s');
    bulkCollectionFailed(
        tag,
        'incomplete ($held of $total stripes) — no answer to the request '
        'within ${limit.inSeconds} s');
  }

  /// At the recipient, after [_fileAskAgain] declined: the file failed
  /// although it was asked for — it is `failed` with its reason at both
  /// ends, and waits for the user's tap. `false` where the file ends for
  /// good instead (never asked, `TTL_media`, no way to the sender).
  bool _fileAskManual(String key, Map<String, dynamic> e, String why,
      FailureReason reason, int complete, int stripes) {
    if (askedCount(e) == 0 || !askAgainFits(why)) return false;
    final from = e['from'] as String;
    final group = e['group'] as String?;
    if (_contacts[from] == null && group == null) return false;
    final msgId = e['msg'] as String;
    final msg = _bulkMessage(e['conv'] as String, msgId);
    if (msg == null) return false;
    e
      ..[kAskManualKey] = true
      ..remove(kAskOpenUntilKey)
      ..remove(kAskedAtKey);
    _bulkIncomingPut(key, e);
    _log.warn('[E2E media-mass-recv-failed] msgId=${msgId.substring(0, 8)} '
        'after ${askedCount(e)} request(s), waits for a tap — $why');
    _mediaFail(msg, reason, why,
        detail: stripes > 0 ? '$complete/$stripes' : null, requestAgain: true);
    _mediaAbortSend(from, key, reason,
        complete: complete, stripes: stripes, groupHex: group);
    return true;
  }

  /// The holder list after a request: the new holders hold the asked
  /// stripes, the earlier ones the rest — at most [kHoldersAtMost]. The
  /// side that asked puts the new ones first; one that did not (an older
  /// sender hands the list to every member) keeps its own first.
  Uint8List _fileHoldersMerged(BulkAnnouncement was, BulkAnnouncement now,
      {required bool asked}) {
    final seen = <String>{};
    final holders = [
      for (final h in asked
          ? [...now.holders, ...was.holders]
          : [...was.holders, ...now.holders])
        if (seen.add('$h')) h,
    ];
    return bulkAnnouncePack(
        transferKey: now.transferKey,
        length: now.length,
        sha256: now.sha256,
        holders: holders.take(kHoldersAtMost).toList(),
        preview: was.preview);
  }

  /// `MT_MEDIA_REQUEST` at the sender.
  void _fileAgainReceived(HarvestEvent event) {
    final from = event.senderUserId.hex;
    if (askAgainSilentForTesting) {
      _log.info('[E2E media-ask-again-recv] from=${from.substring(0, 8)}: '
          'left unanswered (probe)');
      return;
    }
    final asked = imageAgainRead(Uint8List.fromList(event.payload));
    if (asked == null) {
      _log.warn('[E2E media-ask-again-recv] from=${from.substring(0, 8)} '
          'dropped: ${event.payload.length} B, not a request');
      return;
    }
    final (tag, stripes) = asked;
    final s = _mediaSent[tag];
    if (s == null) {
      if (_handOn(event)) {
        // §9.3, §14.2: the identity sent the file, this device did not —
        // "given up" is not for this device alone to say.
        _log.info('[E2E media-ask-again-recv] from=${from.substring(0, 8)} tag '
            '${tag.substring(0, 8)}: no transfer of this tag here — handed to '
            'the other own devices (§14.2)');
        return;
      }
      // Older than `TTL_media` or displaced: no longer held. A contact
      // learns it at once instead of waiting for its limit. A copy says so
      // only with exactly two own devices: then neither holds the file. With
      // more of them nobody knows, and the contact's limit ends it.
      final known = _contacts[from] != null &&
          (!identical(_roleOwnCopyEvent, event) || _devices.length == 2);
      _log.info('[E2E media-ask-again-recv] from=${from.substring(0, 8)} tag '
          '${tag.substring(0, 8)}: no transfer of this tag'
          '${known ? ' — given up' : ''}');
      if (known) _mediaAbortSend(from, tag, FailureReason.senderGaveUp);
      return;
    }
    final to = (s['to'] as List?)?.cast<String>() ?? const <String>[];
    if (!to.contains(from)) {
      _log.info('[E2E media-ask-again-recv] from=${from.substring(0, 8)} tag '
          '${tag.substring(0, 8)}: no party of this transfer');
      return;
    }
    final n = askedCount(s) + 1;
    s
      ..[kAskedKey] = n
      ..remove(kImageAgainKey);
    final msgId = s['msg'] as String;
    final running = _transfersRunning.contains(msgId);
    final answers = running && _placementAnswers(s, from, stripes);
    if (!answers) {
      // Two devices of one party may lack different stripes: both sets
      // count, and the holder list reaches both. No file has more stripes
      // than the bound; what exceeds it names stripes that do not exist.
      final asks = _asksWaiting(s);
      final all = {...?asks[from], ...stripes};
      final most = mycelium.stripeNumber(mycelium.kAtMostObject);
      asks[from] = all.length > most ? stripes : all.toList();
      s[kAskWaitingKey] = asks;
    }
    _mediaSentPut(tag, s);
    if (running) {
      _log.info('[E2E media-ask-again-recv] msgId=${msgId.substring(0, 8)} '
          'request $n: a placement runs — '
          '${answers ? 'its holder list answers' : 'served when it ends'}');
      return;
    }
    _fileAgainServe(tag, takeOver: true);
  }

  /// The requests kept in the sent entry [s]: party -> stripes.
  Map<String, List<int>> _asksWaiting(Map<String, dynamic> s) => {
        for (final e in ((s[kAskWaitingKey] as Map?) ?? const {}).entries)
          e.key as String: (e.value as List).cast<int>(),
      };

  /// The sender record of [msgId], or `null`.
  Map<String, dynamic>? _transferRecordOf(String msgId) =>
      store.loadAreaPrefix(kMediaOutgoingArea, msgId)[msgId];

  /// Whether the running placement of the sent entry [s] answers [from]'s
  /// request for [stripes]: it hands a holder list to [from], has not begun
  /// to hand it out (`net`), and places every asked stripe. The first
  /// announcement answers nobody — a party that asks holds it already.
  bool _placementAnswers(
      Map<String, dynamic> s, String from, List<int> stripes) {
    final r = _transferRecordOf(s['msg'] as String);
    if (r == null || r['announced'] != true || s['net'] == true) return false;
    final onlyTo = r['onlyTo'] as List?, only = r['only'] as List?;
    return (onlyTo == null || onlyTo.contains(from)) &&
        (only == null || only.toSet().containsAll(stripes));
  }

  /// The transfer of [msgId] no longer runs in this process — done, failed
  /// or interrupted: the requests that waited for its end are served. An
  /// interrupted one keeps its record; then they wait for the edge that
  /// resumes it.
  void _transferEnded(String msgId) {
    _transfersRunning.remove(msgId);
    if (_disposed) return;
    for (final e in _mediaSent.entries) {
      if (e.value['msg'] == msgId) return _fileAgainServe(e.key);
    }
  }

  /// At the attach and at every edge, after the records were resumed: the
  /// requests whose placement ended with the last run, or had no mailbox.
  void _fileAgainServeAll() {
    for (final tag in _mediaSent.keys.toList()) {
      _fileAgainServe(tag, resumed: true);
    }
  }

  /// Serves every request kept in the sent entry [tag] with ONE placement
  /// of the stripes they name, its holder list to the asking parties alone
  /// (§9.3). Not while a placement of the message runs or is still to be
  /// resumed: its end comes back here ([_transferEnded]). [takeOver]: a
  /// request arrived — an interrupted placement for other requests does not
  /// wait for its edge then, its parties are served along. [resumed] as in
  /// [_laneThree].
  void _fileAgainServe(String tag,
      {bool takeOver = false, bool resumed = false}) {
    final s = _mediaSent[tag];
    if (s == null || s[kAskWaitingKey] == null) return;
    if (_disposed || myceliumMailbox == null) return;
    final msgId = s['msg'] as String;
    if (_transfersRunning.contains(msgId)) return;
    final asks = _asksWaiting(s);
    final left = _transferRecordOf(msgId);
    if (left != null) {
      final parties = (left['onlyTo'] as List?)?.cast<String>();
      if (!takeOver || parties == null) {
        _log.info('[E2E media-ask-again-recv] msgId=${msgId.substring(0, 8)} '
            '${asks.length} request(s) wait — the placement before them '
            'resumes at the next edge');
        return;
      }
      final only = (left['only'] as List).cast<int>();
      for (final p in parties) {
        asks[p] = {...?asks[p], ...only}.toList();
      }
    }
    final n = askedCount(s);
    final conv = s['conv'] as String;
    final group = _groups.containsKey(conv) ? conv : null;
    final msg = _bulkMessage(conv, msgId);
    final kt = s['kt'] as String?;
    final path = s['object'] as String?;
    Uint8List? object;
    if (kt != null && path != null && s['own'] != true) {
      object = MediaStore.instance.readAll(path);
      if (object != null &&
          bytesToHex(SodiumFFI().sha256(object)) != s['sha']) {
        object = null;
      }
    }
    final total = object == null ? 0 : mycelium.stripeNumber(object.length);
    // A request that names a stripe the file does not have is refused by
    // itself; the others are served.
    final refused = [
      for (final a in asks.entries)
        if (msg == null || object == null || a.value.any((x) => x >= total))
          a.key,
    ];
    for (final p in refused) {
      _log.info('[E2E media-ask-again-recv] tag ${tag.substring(0, 8)} '
          'request $n: the file is no longer held');
      _mediaAbortSend(p, tag, FailureReason.senderGaveUp, groupHex: group);
      asks.remove(p);
    }
    if (msg == null || object == null || asks.isEmpty) {
      if (left != null) _transferRecordDrop(left);
      s.remove(kAskWaitingKey);
      _mediaSentPut(tag, s);
      if (msg != null) {
        _mediaFail(msg, FailureReason.senderGaveUp,
            'asked again, but the file is no longer held');
      }
      return;
    }
    final stripes = {for (final l in asks.values) ...l}.toList()..sort();
    final r = <String, dynamic>{
      'conv': msg.conversationId,
      'msg': msg.id,
      'lane': 'mass',
      'kt': kt,
      'object': path,
      'own': false,
      'sha': s['sha'],
      'announced': true,
      'meta': base64Encode(proto.ContentMetadata().writeToBuffer()),
      'only': stripes,
      'onlyTo': asks.keys.toList(),
      'at': DateTime.now().millisecondsSinceEpoch,
    };
    // The record first: from here on it carries the requests, also over a
    // restart; a process that ends between the two serves them twice, never
    // not at all.
    _transferRecordPut(r);
    s.remove(kAskWaitingKey);
    _mediaSentPut(tag, s);
    _log.info('[E2E media-ask-again-recv] msgId=${msg.id.substring(0, 8)} '
        'request $n: places ${stripes.length} of $total stripes again for '
        '${asks.length} party(ies)');
    _transfersRunning.add(msg.id);
    unawaited(_laneThree(msg, object, r, resumed: resumed)
        .whenComplete(() => _transferEnded(msg.id)));
  }
}
