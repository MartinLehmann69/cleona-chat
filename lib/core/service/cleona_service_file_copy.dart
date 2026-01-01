// A file on several own devices (v4_2 §9.4 "A file on several own devices",
// §14.2, §14.7 Type 18; owner S477 E-12 and E-14).
//
// THE COPY. One own device collects the announcement of a file and mirrors
// it; every other one holds the file as a COPY: an entry of the area
// `kBulkIncomingArea` like any other, marked [kCopyKey]. A copy asks for no
// stream, joins none and sends no abort. Where holders are named it collects
// from them by this device's own download rule; until then the file is shown
// as not loaded ([CleonaServiceFileCopy._copyWait]), and a tap asks the
// sender once for the stripes not on disk (§9.3). A failed copy shows its
// reason here only, and its entry stays until `TTL_media`: a holder list may
// still come.
//
// WHO ACKNOWLEDGES. The first own device to decode the object (§9.2). A
// device that has the holder list another own device wrote does not
// ([kOwnListKey]): that one decoded it first. Where two own devices collect
// from the holders the sender named, neither knows of the other and both
// say it; a second acknowledgement of one message changes nothing at the
// sender.
//
// THE SENDER'S ABORT reaches every own device, also where only one of them
// asked: [CleonaServiceFileCopy._fileAbortPassedOver].
//
// WHERE THE COPY COMES FROM. The device that received the object owes it to
// the others ([CleonaServiceFileCopy._ownCopyOwe]): one record per transfer
// in [kOwnCopyArea], stored before the entry goes. It places the stripes the
// named holders do not hold on lane 3 under the same `K_T` and writes the
// holder list, mirrored like the ones of the sender. Where no holder
// accepted, or the connection is metered and the user's rule for mobile data
// does not allow the upload ([CleonaServiceFileCopy._ownCopyUploadAllowed]),
// the record waits for the next edge of §8.2, within `TTL_media`. No clock.
part of 'cleona_service.dart';

/// Key in the recipient's lane 2/3 entry: the announcement came as the
/// mirror of another own device. 4.2.10 and older carry the key along unread.
const String kCopyKey = 'copy';

/// Key in the recipient's entry: the holder list another own device wrote
/// for this file is merged in — that device has acknowledged the file.
const String kOwnListKey = 'ownList';

/// Key in the entry of a copy: the user tapped the file on this device, so
/// the download rule does not decide any more
/// ([CleonaServiceFileCopy._copyMayCollect]).
const String kCopyTapKey = 'copyTap';

/// Key in the entry of a file this device collected itself: another own
/// device mirrored the same announcement, so it collected it as well, and the
/// stream may go to that one ([CleonaServiceFileCopy._twinHoldsToo]). 4.2.10
/// and older carry the key along unread.
const String kTwinKey = 'twin';

/// Key in the entry: the file itself came to this device — it joined the
/// stream, or collected the holder list the sender wrote on its own account.
const String kJoinedKey = 'joined';

/// Area of the files this device owes to the other own devices: one record
/// per transfer under its hex tag — message, sender, `K_T`, SHA-256, where
/// the object lies, and `only`: the stripes no named holder has (absent: all).
const String kOwnCopyArea = 'media_own_copy';

/// At most this many files wait to be placed, the oldest gives way (§9.4,
/// §20.2).
const int _kOwnCopyAtMost = 64;

/// A holder list that came before its announcement: the lane 3 announcement
/// it is, its sender, and whether another own device wrote it.
typedef _HoldersEarly = ({Uint8List list, String from, bool own});

extension CleonaServiceFileCopy on CleonaService {
  /// Whether nothing of the file [e] is on its way to this device by itself:
  /// a mirror (§9.4), or a device that collected the announcement like its
  /// twin did and to which neither the stream nor the sender's list came.
  bool _isCopy(Map<String, dynamic> e) =>
      e[kCopyKey] == true || (e[kTwinKey] == true && e[kJoinedKey] != true);

  /// The mirror [frame] of an announcement "stream possible" arrived. Where
  /// this device collected the announcement itself, its mirror is dropped as
  /// a second delivery; what it tells is kept here: another own device may
  /// get the stream, and the sender serves one. Shown as loading, the file
  /// goes back to not loaded — a tap asks, an offer or a holder list still
  /// loads it. An announcement that names holders serves both devices and
  /// changes nothing.
  void _twinHoldsToo(proto.ApplicationFrame frame) {
    final a = bulkAnnounceUnpack(Uint8List.fromList(frame.payload));
    if (a == null || a.holders.isNotEmpty) return;
    final tag = tagHex(bulkTag(a.transferKey));
    final e = _bulkIncoming[tag];
    if (e == null) {
      // Collected here in this moment, its entry not made yet
      // (`_bulkAnnounceReceived` takes the mark over) — or a plain mirror.
      _twinEarly.add(tag);
      while (_twinEarly.length > _kStreamHoldersEarlyAtMost) {
        _twinEarly.remove(_twinEarly.first);
      }
      return;
    }
    if (e[kCopyKey] == true ||
        e[kTwinKey] == true ||
        e['from'] != bytesToHex(Uint8List.fromList(frame.senderUserId))) {
      return;
    }
    // The sender's holders are named already: they serve this device too.
    final named = bulkAnnounceUnpack(hexToBytes(e['announce'] as String))
            ?.holders
            .isNotEmpty ??
        false;
    if (named && e[kOwnListKey] != true) return;
    e[kTwinKey] = true;
    _bulkIncomingPut(tag, e);
    final msg = _bulkMessage(e['conv'] as String, e['msg'] as String);
    _log.info('[E2E media-twin] '
        'msgId=${(e['msg'] as String).substring(0, 8)}: another own device '
        'received it too, joined here ${e[kJoinedKey] == true}');
    if (named ||
        e[kJoinedKey] == true ||
        msg == null ||
        msg.mediaState != MediaDownloadState.downloading) {
      return;
    }
    msg.mediaState = MediaDownloadState.announced;
    _transferProgressEnd(msg.id);
    persistMessage(msg.conversationId, msg);
    onStateChanged?.call();
  }

  /// The sender's holder list in [event] came to this device itself, and not
  /// as the answer to a request: this one is the recipient that asks and
  /// answers for the file (§9.3), also where a twin collected the
  /// announcement too. Never for a mirror.
  void _sendersListHere(Map<String, dynamic> e, HarvestEvent event) {
    if (e[kCopyKey] != true &&
        askedCount(e) == 0 &&
        !identical(_roleOwnCopyEvent, event)) {
      e[kJoinedKey] = true;
    }
  }

  /// Whether [event] is a holder list another own device wrote for this one.
  /// What a contact sent carries its delivery identifier through the mirror
  /// (§20.2, `_myceliumMirror`); a list written by an own device has none. In
  /// a group no own device writes one, and a frame that waited for its
  /// invitation has lost the identifier.
  bool _isOwnHolderList(HarvestEvent event) =>
      identical(_roleOwnCopyEvent, event) &&
      event.deliveryId == null &&
      event.groupId == null;

  /// Keeps the holder list [payload] until its announcement comes; a second
  /// one of the same object is merged with the first.
  void _holdersEarlyKeep(String key, String from, Uint8List payload,
      BulkAnnouncement a, {required bool own}) {
    final before = _streamHoldersEarly.remove(key);
    final was = before == null ? null : bulkAnnounceUnpack(before.list);
    final same = was != null &&
        before!.from == from &&
        was.length == a.length &&
        tagHex(was.sha256) == tagHex(a.sha256);
    _streamHoldersEarly[key] = (
      list: same ? _fileHoldersMerged(was, a, asked: own) : payload,
      from: from,
      own: own || same && before.own,
    );
    while (_streamHoldersEarly.length > _kStreamHoldersEarlyAtMost) {
      _streamHoldersEarly.remove(_streamHoldersEarly.keys.first);
    }
  }

  /// The copy [e] names no holder yet: there is nothing to collect, and it
  /// asks for no stream. Marked as started — the list, when it comes, starts
  /// the collection if the download rule still allows it
  /// ([_copyMayCollect]); until then the file stays shown as not loaded.
  bool _copyWait(String tag, Map<String, dynamic> e) {
    e['started'] = true;
    _bulkIncomingPut(tag, e);
    _log.info('[E2E media-copy-wait] '
        'msgId=${(e['msg'] as String).substring(0, 8)}: no holder named yet');
    // A request made by a tap is still open — after a restart its limit
    // (§9.3) runs on for the rest. Where both run, the second finds the
    // request decided ([kAskedAtKey]).
    final at = e[kAskedAtKey] as int?;
    final a = bulkAnnounceUnpack(hexToBytes(e['announce'] as String));
    final p = myceliumMailbox;
    if (at != null && a != null && p != null) {
      final total = mycelium.stripeNumber(a.length);
      final limit = _askAgainLimit(
          total - p.bulkCollector.held(hexToBytes(tag)).length);
      final left =
          at + limit.inMilliseconds - DateTime.now().millisecondsSinceEpoch;
      askAgainLimitStart(Duration(milliseconds: left < 0 ? 0 : left),
          () => _fileAskUnanswered(tag, at, total, limit));
    }
    return true;
  }

  /// The user tapped the copy [e]: a holder list still to come starts its
  /// collection, whatever the download rule says.
  void _copyTapped(String tag, Map<String, dynamic> e) {
    e
      ..['started'] = true
      ..[kCopyTapKey] = true;
    _bulkIncomingPut(tag, e);
  }

  /// A holder list came for the started entry [e]. A copy collects "by its
  /// own download rule" (§9.4), and nothing of it was on the way before: the
  /// rule is asked again now, for the connection may be another one than at
  /// the announcement. Refused, the file stays shown as not loaded until a
  /// tap, also over a restart. A tapped copy, a collection that runs and
  /// every entry that is no copy keep the decision made for them.
  bool _copyMayCollect(String tag, Map<String, dynamic> e) {
    if (!_isCopy(e) || e[kCopyTapKey] == true || _collectionOpen(tag)) {
      return true;
    }
    final conv = e['conv'] as String;
    final size = _bulkMessage(conv, e['msg'] as String)?.fileSize ??
        bulkAnnounceUnpack(hexToBytes(e['announce'] as String))?.length ??
        0;
    if (_loadsByItself(conv, e['mime'] as String?, size)) return true;
    e.remove('started');
    _bulkIncomingPut(tag, e);
    _log.info('[E2E media-copy-held] '
        'msgId=${(e['msg'] as String).substring(0, 8)}: holders named, the '
        'download is left to the user (metered $_meteredNow)');
    return false;
  }

  /// Whether the sender of the copy [e] answers a request for a file it
  /// streamed (§9.4): one that has shown the bit of private doors (§16.2.5).
  /// An older one keeps nothing of a stream and would only give up.
  bool _copyMayAsk(Map<String, dynamic> e) =>
      capabilitiesOf(e['from'] as String) & kCapPrivateDoor != 0;

  /// Whether the tap on the copy [e] asks the sender: no holder is named,
  /// so there is nothing to collect, and no request is open. A copy whose
  /// collection ended carries [kAskManualKey] already ([_copyFailed]).
  bool _copyTapAsks(Map<String, dynamic> e) =>
      _isCopy(e) &&
      e[kAskedAtKey] == null &&
      _copyMayAsk(e) &&
      (bulkAnnounceUnpack(hexToBytes(e['announce'] as String))
              ?.holders
              .isEmpty ??
          false);

  /// The collection of the copy [e] ended without the object, or the sender
  /// gave the file up ([told]): `failed` on this device only (§9.4). The
  /// entry and the opened stripes stay for a holder list still to come — past
  /// `TTL_media` no holder has a piece, and both go.
  bool _copyFailed(String key, Map<String, dynamic> e, String why,
      {FailureReason? told, String? detail}) {
    final (reason, complete, stripes) = _collectionFailureReason(why);
    // The next request is the user's (§9.3) — not where the sender itself
    // said that it cannot help.
    final again = told == null && askAgainFits(why) && _copyMayAsk(e);
    e
      ..remove(kAskOpenUntilKey)
      ..remove(kAskedAtKey)
      // It waits — for a tap where the sender answers one, else for a holder
      // list — and no start collects it again by itself (`_bulkResume`).
      ..[kAskManualKey] = true;
    if (why.startsWith('expired')) {
      _bulkIncomingRemove(key);
      myceliumMailbox?.bulkCollector.abandon(hexToBytes(key));
    } else {
      _bulkIncomingPut(key, e);
    }
    final msg = _bulkMessage(e['conv'] as String, e['msg'] as String);
    if (msg != null) {
      _mediaFail(msg, told ?? reason, why,
          detail: detail ?? (stripes > 0 ? '$complete/$stripes' : null),
          requestAgain: again);
    }
    return true;
  }

  /// `MT_MEDIA_ABORT` of the sender for the entry [e] of a device that did
  /// not ask. "Given up by the sender" is passed over: it may answer the
  /// request of another own device (§9.3), and it ends nothing where the file
  /// can still come — holders are named, a stream runs, or another own device
  /// may still place the file (§9.4). So is "no holder accepted" while holders
  /// are named and another own device exists: then it can only be the answer
  /// to that device's request, and the named holders still hold their pieces.
  /// `false`: the file ends — for every
  /// other reason, which both ends show (§9.4 "Reasons"), and where the
  /// sender lost the file before anything of it was named, and nothing else
  /// can bring it. Of two twins ([kTwinKey]) the one that collected the abort
  /// itself shows it; to the other it is [mirrored]. So one own device always
  /// names the reason.
  bool _fileAbortPassedOver(
      String key, Map<String, dynamic> e, FailureReason reason,
      {required bool mirrored}) {
    if (askedCount(e) > 0) return false;
    final a = bulkAnnounceUnpack(hexToBytes(e['announce'] as String));
    final named = a?.holders.isNotEmpty ?? false;
    final refusal = reason == FailureReason.noHolder &&
        named &&
        _ownCopyDevices().isNotEmpty;
    if (reason != FailureReason.senderGaveUp && !refusal) return false;
    final comes = named ||
        (myceliumMailbox?.streamReceives(hexToBytes(key)) ?? false);
    final elsewhere = e[kCopyKey] == true || (_isCopy(e) && mirrored);
    if (!comes && !elsewhere) return false;
    _log.info('[E2E media-abort] '
        'msgId=${(e['msg'] as String).substring(0, 8)}: '
        '${reason.wireName} ends nothing here, this device did not ask');
    return true;
  }

  /// The other own devices that can be reached on the own line (§14.1).
  List<Uint8List> _ownCopyDevices() => [
        for (final d in _devices.values)
          if (!d.isThisDevice) ?_ownLineDeviceId(d.deviceId),
      ];

  /// The object of the entry [e] decoded here: while another own device
  /// exists, this one owes it the stripes the named holders do not hold —
  /// after a stream to the end all of them. Not where the entry is a copy, or
  /// the holders named by the sender hold everything (lane 3, and every group:
  /// §17.6 last paragraph). [path]: the stored file; [stored]: it is the
  /// object itself — a voice message is unwrapped, then the object is kept
  /// next to it, encrypted, until it is placed.
  void _ownCopyOwe(
      String tag, Map<String, dynamic> e, Uint8List object, String path,
      {required bool stored}) {
    if (_isCopy(e) || e['group'] != null || _ownCopyDevices().isEmpty) return;
    final a = bulkAnnounceUnpack(hexToBytes(e['announce'] as String));
    if (a == null) return;
    List<int>? only;
    if (a.holders.isNotEmpty) {
      // The holders have what the recipient named when its stream fell back;
      // without that they have all of it.
      final named = (e[kStreamGaveUpKey] as List?)?.cast<int>().toSet();
      if (named == null) return;
      only = [
        for (var s = 0; s < mycelium.stripeNumber(object.length); s++)
          if (!named.contains(s)) s,
      ];
      if (only.isEmpty) return;
    }
    final msgId = e['msg'] as String;
    try {
      final all = store.loadArea(kOwnCopyArea).entries.toList()
        ..sort((x, y) => (x.value['at'] as int).compareTo(y.value['at'] as int));
      for (var i = 0; i <= all.length - _kOwnCopyAtMost; i++) {
        final old = all[i];
        _log.info('[E2E media-own-copy] '
            'msgId=${(old.value['msg'] as String).substring(0, 8)}: more than '
            '$_kOwnCopyAtMost files wait — the oldest gives way');
        _ownCopyDrop(old.key, old.value);
      }
      final at = stored ? path : '$profileDir/media/.own_copy_$msgId';
      if (!stored) MediaStore.instance.writeBytes(at, object);
      store.putEntry(kOwnCopyArea, tag, {
        'msg': msgId,
        'from': e['from'],
        'kt': bytesToHex(a.transferKey),
        'sha': bytesToHex(a.sha256),
        'length': object.length,
        'mime': e['mime'] ?? '',
        'object': at,
        'own': !stored,
        'at': e['at'] ?? DateTime.now().millisecondsSinceEpoch,
        'only': ?only,
      });
    } catch (x) {
      _log.warn('[E2E media-own-copy] msgId=${msgId.substring(0, 8)}: not '
          'recorded — $x');
      return;
    }
    unawaited(_ownCopyRun());
  }

  /// Whether a file of [bytes] and [mime] may be uploaded for the other own
  /// devices over the connection of this moment (§9.4): always while it is
  /// unmetered; metered only where the user allows automatic loading on
  /// mobile data in this chat and the file is within their limit for its
  /// type. [from] is the chat: only files of a 1:1 chat are recorded
  /// ([_ownCopyOwe]). Unknown counts as metered on a phone, as for the cover
  /// stream (`coverMeteredRead`). Refused, the file waits for the next edge;
  /// a changed setting is none. The ONE place that decides it.
  bool _ownCopyUploadAllowed(
          {required String from, required int bytes, required String mime}) =>
      !_meteredNow ||
      _autoLoadOf(from).shouldAutoDownload(mime, bytes, metered: true);

  /// Places what this device owes, one file after the other, so that own
  /// files never crowd what the user sends out of the queue of the placer.
  /// Called where a record is made, at the attach and at the edges of §8.2;
  /// a call while it runs makes it go over the records once more.
  Future<void> _ownCopyRun() async {
    _ownCopyAgain = true;
    if (_ownCopyRunning) return;
    _ownCopyRunning = true;
    try {
      while (_ownCopyAgain) {
        _ownCopyAgain = false;
        final all = _disposed || myceliumMailbox == null
            ? const <MapEntry<String, Map<String, dynamic>>>[]
            : (store.loadArea(kOwnCopyArea).entries.toList()
              ..sort((x, y) =>
                  (x.value['at'] as int).compareTo(y.value['at'] as int)));
        for (final e in all) {
          await _ownCopyPlace(e.key, e.value);
          if (_disposed) return;
        }
      }
    } catch (x) {
      // The host stopped under the placement: the records stay.
      _log.warn('[E2E media-own-copy] interrupted — $x');
    } finally {
      _ownCopyRunning = false;
    }
  }

  Future<void> _ownCopyPlace(String tag, Map<String, dynamic> r) async {
    final p = myceliumMailbox;
    if (p == null || ownCopyOffForTesting) return;
    final short = (r['msg'] as String).substring(0, 8);
    final to = _ownCopyDevices().firstOrNull;
    final old = (r['at'] as int) <
        DateTime.now().subtract(kTtlMedia).millisecondsSinceEpoch;
    if (to == null || old) return _ownCopyDrop(tag, r);
    if (!_ownCopyUploadAllowed(
        from: r['from'] as String,
        bytes: r['length'] as int, mime: r['mime'] as String)) {
      _log.info('[E2E media-own-copy] msgId=$short waits — metered connection');
      return;
    }
    final object = _transferObjectLoad(r);
    if (object == null) {
      _log.info('[E2E media-own-copy] msgId=$short: the file is gone or '
          'changed — not placed');
      return _ownCopyDrop(tag, r);
    }
    final placed = await p.bulkPlaceForOwnDevice(to, object,
        transferKey: hexToBytes(r['kt'] as String),
        only: (r['only'] as List?)?.cast<int>().toSet());
    if (_disposed) return;
    if (placed.failed) {
      _log.info('[E2E media-own-copy] msgId=$short waits for the next edge — '
          '${placed.reason ?? 'no holder accepted'}');
      return;
    }
    // Deleted while it was placed: nobody needs the list any more.
    if (!store.areaKeys(kOwnCopyArea).contains(tag)) return;
    // The holder list of that transfer, in the form the sender would write
    // it; without a delivery identifier ([_isOwnHolderList]).
    final list = proto.ApplicationFrame()
      ..messageType = proto.MessageType.MT_MEDIA_HOLDERS
      ..messageId = SodiumFFI().randomBytes(16)
      ..timestampMs = Int64(DateTime.now().millisecondsSinceEpoch)
      ..senderUserId = hexToBytes(r['from'] as String)
      ..recipientUserId = identity.userId
      ..payload = p.bulkAnnouncement(placed);
    _sendTwinSync(proto.TwinSyncType.DELIVERY_MIRROR,
        Uint8List.fromList(list.writeToBuffer()));
    _ownCopyDrop(tag, r);
    _log.info('[E2E media-own-copy] msgId=$short placed, '
        'holders=${placed.holders.length} pieces=${placed.pieces}'
        '${placed.decodable ? '' : ', not decodable by itself'}');
  }

  /// The record [r] goes, and the object where it was kept for it alone.
  void _ownCopyDrop(String tag, Map<String, dynamic> r) {
    try {
      store.removeEntry(kOwnCopyArea, tag);
    } catch (x) {
      _log.warn('[E2E media-own-copy] record not removed — $x');
    }
    if (r['own'] == true) MediaStore.instance.delete(r['object'] as String);
  }

  /// A holder list came for a file shown as failed: it can be loaded again,
  /// and its old reason goes.
  void _fileOfferedAgain(Map<String, dynamic> e) {
    final msg = _bulkMessage(e['conv'] as String, e['msg'] as String);
    if (msg == null || msg.mediaState != MediaDownloadState.failed) return;
    msg
      ..mediaState = MediaDownloadState.announced
      ..failureReason = null
      ..failureDetail = null
      ..requestAgain = false;
    persistMessage(msg.conversationId, msg);
    onStateChanged?.call();
  }
}
