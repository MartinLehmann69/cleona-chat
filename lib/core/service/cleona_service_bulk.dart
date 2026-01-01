// S398 P2b — lane 3 of §9.4 at the app: a file of 256 KB or more.
//
// SENDING. After the consent (§9.4 "Consent", §24.4.5) the object is
// striped, sealed under a fresh `K_T` and placed ONCE with always-on holders
// (mycelium `bulk_place.dart`, D-30). Only then goes the announcement —
// `K_T`, length, SHA-256, the holders, a micro preview
// (`bulk_announce.dart`) — to every recipient as an ordinary sealed message
// (`MT_MEDIA_ANNOUNCE`, §4.3), one leg per member in a group (§16.2). The
// message is `resting` while the pieces are placed and takes its state from
// the announcement like text (§9.1). Nothing accepted: `failed` (§22.5.1
// "no volunteer and no holder accepted anything").
//
// RECEIVING. The announcement becomes a bubble `announced` with the preview;
// the recipient collects from exactly the named holders (§9.4 "Lane 3,
// collection"), mycelium checks the SHA-256, the object goes encrypted into
// the media store. The entry of the store area [kBulkIncomingArea] of this
// identity is the ONE record of an announced object and of its collection
// (S401): `K_T`, length, SHA-256 and holders (the announcement), the
// message it belongs to, and whether collecting has begun. The delivery
// layer keeps no second list: after a restart [_bulkResume] hands every
// begun collection over again, with its callbacks, to the collector of this
// identity's mailbox; the stripes already complete lie in this identity's
// folder under its key (`mycelium/lib/bulk_disk.dart`).
//
// Q1 (§9.4, D-29). The acknowledgement of the announcement is what sets
// `delivered` at the sender, and it goes only once the object decoded: the
// mycelium receipt (0x11) is held back ([_bulkReceiptLater], asked by
// `message.dart` for every copy) and sent with the app's DELIVERY_RECEIPT
// from [bulkObjectArrived]. The identifier it needs stands in the store entry,
// so a held receipt survives a restart; a copy arriving after the object
// was stored is receipted at once — the second chance for a lost receipt.
//
// PROGRESS (§22.5.1 `TransferPhase`): `seeding` / `available` at the
// sender, `collecting` at the recipient — beside the delivery state, never
// folded into it. At most one event per whole percent.
//
// INTERRUPTIONS AND FAILURE (S398-W1, D-34): the sender's record, the resume
// after a restart, "in the network", the reasons and the abort both ways
// live in `cleona_service_transfer.dart`. A collection that fails for good
// (every holder "nothing here", `TTL_media`, rounds without a new stripe) is
// `failed` with its reason here and at the sender.
//
// Lane 2 (a volunteer, §17.6, S398 P3b) lives in `cleona_service_stream.dart`
// and shares the recipient's half with this file: its announcement is the
// same `MT_MEDIA_ANNOUNCE` with the flag "stream possible" and no holder
// yet; a stream that falls back sends the holders afterwards under the SAME
// `K_T` (`MT_MEDIA_HOLDERS`), so the tag, the entry and the held receipt
// stay those of the announcement.

part of 'cleona_service.dart';

/// Store area: announced lane 3 objects of THIS identity, keyed by the hex
/// transfer tag. An entry lives from the announcement until the object is
/// stored, or until the collection failed for good (S398-W1, D-34: the file
/// is then `failed` with its reason); older than `TTL_media` no holder has
/// the pieces (§9.4).
const String kBulkIncomingArea = 'bulk_incoming';

/// At most this many announced objects are remembered; the oldest gives
/// way (§20.2). Far above the 32 open collections of mycelium, because an
/// announcement without auto-download waits for the user's click.
const int _kBulkIncomingAtMost = 1024;

/// At most this many progress entries (one per running transfer).
const int _kTransferProgressAtMost = 256;

extension CleonaServiceBulk on CleonaService {
  // ── Progress ──────────────────────────────────────────────────────────

  /// Records and reports the progress of [messageId]. Only a change of the
  /// whole percent or of the phase goes out.
  ///
  /// [done] of [total] parts (stripes, §9.4) ride along (S436 F2): they are
  /// recorded on every call, so the record and the state snapshot carry the
  /// current count, but they never cause a report of their own — no more
  /// reports than the percent makes. `total == 0`: no count known.
  void _transferProgress(
      String conversationId, String messageId, TransferPhase phase, int percent,
      {int done = 0, int total = 0}) {
    final p = percent.clamp(0, 100);
    final t = total < 0 ? 0 : total;
    final d = done.clamp(0, t);
    final last = _transferProgressMap[messageId];
    _transferProgressMap[messageId] =
        (phase: phase, percent: p, done: d, total: t);
    if (last != null && last.phase == phase && last.percent == p) return;
    while (_transferProgressMap.length > _kTransferProgressAtMost) {
      _transferProgressMap.remove(_transferProgressMap.keys.first);
    }
    // S436 F2-a measurement (local log only): whether the service reported
    // and whether anyone listened — once per phase and per tenth, so at
    // most 13 lines per transfer and side.
    if (last == null || last.phase != phase || last.percent ~/ 10 != p ~/ 10) {
      _log.info('[E2E media-progress] msgId=${_short8(messageId)} '
          'phase=${phase.wireName} percent=$p parts=$d/$t '
          'listener=${onMediaTransferProgress != null}');
    }
    onMediaTransferProgress?.call(conversationId, messageId, phase, p);
  }

  /// The pieces a sender handed over, counted in parts (stripes of
  /// `kPiecesPerStripe` pieces, §9.4) — the unit the recipient counts in.
  ({int done, int total}) _piecesAsParts(int sent, int total) => (
        done: sent.clamp(0, total) ~/ mycelium.kPiecesPerStripe,
        total: (total + mycelium.kPiecesPerStripe - 1) ~/
            mycelium.kPiecesPerStripe,
      );

  static String _short8(String id) => id.length > 8 ? id.substring(0, 8) : id;

  void _transferProgressEnd(String messageId) =>
      _transferProgressMap.remove(messageId);

  /// Probe access (S435 D-1): a progress report through the same path a
  /// running transfer takes — recorded and handed to
  /// [onMediaTransferProgress].
  @visibleForTesting
  void transferProgressForTesting(String conversationId, String messageId,
          TransferPhase phase, int percent, {int done = 0, int total = 0}) =>
      _transferProgress(conversationId, messageId, phase, percent,
          done: done, total: total);

  /// Probe access (S435 D-1): the silent end of a transfer, as
  /// `_mediaFail` has it — the record goes, no event goes out.
  @visibleForTesting
  void transferProgressEndForTesting(String messageId) =>
      _transferProgressEnd(messageId);

  // ── Sending ───────────────────────────────────────────────────────────

  /// Lane 3 for [msg]: place [object], then announce. Runs detached from
  /// `sendMediaMessage` — placing 1 MB takes about 50 s at `R_bulk`
  /// (§9.4), and neither the GUI nor the IPC call may wait for it.
  ///
  /// S398-W1: a record under a fresh `K_T` is stored first; the placement
  /// and the announcement are `_laneThree` (`cleona_service_transfer.dart`),
  /// which a restart resumes from the same record.
  Future<void> _bulkSend({
    required UiMessage msg,
    required Uint8List object,
    required proto.ContentMetadata metadata,
    required Uint8List? preview,
  }) async {
    final r = _transferRecordNew(msg, object,
        lane: 'mass',
        transferKey: transferKeyDraw(),
        metadata: metadata,
        preview: preview);
    _transfersRunning.add(msg.id);
    try {
      await _laneThree(msg, object, r);
    } finally {
      _transferEnded(msg.id);
    }
  }

  // ── Receiving ─────────────────────────────────────────────────────────

  /// `MT_MEDIA_ANNOUNCE`: the announcement of lane 3. The two-stage path
  /// of V3 and the V4.1 offer (`BulkAnnounce`, marker 0xB1) are gone — 4.2
  /// has no compatibility branch (D-21): a payload that is not a lane 3
  /// announcement makes no bubble.
  void _bulkAnnounceReceived(HarvestEvent event) {
    final senderHex = event.senderUserId.hex;
    final msgId = event.messageId.hex;
    final a = bulkAnnounceUnpack(Uint8List.fromList(event.payload));
    if (a == null) {
      _log.warn('[E2E media-announce-mass-recv] from=${senderHex.substring(0, 8)} '
          'msgId=${msgId.substring(0, 8)} dropped: not a lane 3 announcement '
          '(${event.payload.length} B)');
      return;
    }
    final mismatch = _checkGroupPostMembership(event, senderHex);
    if (mismatch == null) return;
    final conversationId =
        event.groupId != null ? event.groupId!.hex : senderHex;
    final tag = tagHex(bulkTag(a.transferKey));
    final known = _bulkIncoming[tag];
    if (known != null) {
      // A second copy (§7.1) — or the full announcement of a sender that
      // restarted before its "stream possible" went out for sure
      // (`_transferResume`): it names the holders the first one did not.
      final was = bulkAnnounceUnpack(hexToBytes(known['announce'] as String));
      if (was != null && was.holders.isEmpty && a.holders.isNotEmpty &&
          known['from'] == senderHex && was.length == a.length &&
          tagHex(was.sha256) == tagHex(a.sha256)) {
        known['announce'] = bytesToHex(Uint8List.fromList(event.payload));
        // As for a holder list (`_streamHoldersReceived`): the rule first.
        final collects =
            known['started'] == true && _copyMayCollect(tag, known);
        _sendersListHere(known, event);
        _bulkIncomingPut(tag, known);
        if (collects) _bulkCollectStart(tag);
      }
      return;
    }
    final metadata = event.contentMetadata ?? proto.ContentMetadata();
    final size =
        metadata.fileSize.toInt() > 0 ? metadata.fileSize.toInt() : a.length;
    final msg = UiMessage(
      id: msgId,
      conversationId: conversationId,
      senderNodeIdHex: senderHex,
      text: metadata.filename,
      // §22.5.3: display and sorting rely on the local arrival time only.
      timestamp: event.harvestedAt,
      type: _msgTypeFromMime(metadata.mimeType),
      status: MessageStatus.delivered,
      isOutgoing: false,
      mimeType: metadata.mimeType,
      fileSize: size,
      filename: metadata.filename,
      thumbnailBase64: a.preview.isNotEmpty ? base64Encode(a.preview) : null,
      mediaState: MediaDownloadState.announced,
      membershipMismatch: mismatch,
      postId: event.postIdHex,
      transcriptText:
          metadata.transcriptText.isNotEmpty ? metadata.transcriptText : null,
      transcriptLanguage:
          metadata.transcriptText.isNotEmpty ? metadata.transcriptLanguage : null,
      transcriptConfidence: metadata.transcriptText.isNotEmpty
          ? metadata.transcriptConfidence.toDouble()
          : null,
    );
    final isGroup = _groups.containsKey(conversationId);
    final isNew = _addMessageToConversation(conversationId, msg, isGroup: isGroup);
    // Lane 2: the holder list of a fallen-back stream may have overtaken
    // its announcement (both from the post box in one run).
    final early = a.stream ? _streamHoldersEarly.remove(tag) : null;
    // §9.4 "A file on several own devices": the mirror of another own device.
    // The identifier it carries is the one an acknowledgement names (§9.2).
    final copy = identical(_roleOwnCopyEvent, event);
    final mirroredId = copy ? event.deliveryId : null;
    // Collected here while the mirror of another own device was already in.
    // Only for an announcement without holders, as for a mirror that comes
    // later: the note may be left over from a file that ended before it.
    final twin = _twinEarly.remove(tag) &&
        !copy &&
        early == null &&
        a.holders.isEmpty;
    _bulkIncomingPut(tag, {
      'conv': conversationId,
      'msg': msgId,
      'from': senderHex,
      if (event.groupId != null) 'group': event.groupId!.hex,
      'announce': bytesToHex(early?.list ?? Uint8List.fromList(event.payload)),
      'mime': metadata.mimeType,
      'at': DateTime.now().millisecondsSinceEpoch,
      if (copy) kCopyKey: true,
      if (twin) kTwinKey: true,
      if (early?.own ?? false) kOwnListKey: true,
      'receipt': ?_bulkReceiptsHeld.remove(msgId) ??
          (mirroredId == null ? null : bytesToHex(mirroredId)),
      if (streamRemainderForTesting != null)
        kStreamGaveUpKey: streamRemainderForTesting!.toList()..sort(),
    });
    final auto = _loadsByItself(conversationId, metadata.mimeType, size);
    // Without the file name: it is the text of the notification posted
    // below, and that "is not written to a log" (§22.8). S436 F2-a: with the
    // auto-download decision — without it the bubble waits for a click and
    // no progress can show.
    _log.info('[E2E media-announce-mass-recv] from=${senderHex.substring(0, 8)} '
        'msgId=${msgId.substring(0, 8)} '
        'size=${a.length} holders=${a.holders.length} stream=${a.stream} '
        'preview=${a.preview.length} B '
        'parts=${mycelium.stripeNumber(a.length)} '
        'autoDownload=$auto (metered $_meteredNow)');
    if (isNew &&
        !_shouldSuppressNotification(conversationId)) {
      // The sound only, as before S422 — through the one helper, so the
      // rule of §22.8/D-125 decides who plays it.
      _signalNotification(
          soundName: conversations[conversationId]?.notificationSoundName,
          vibrate: false);
      final senderName =
          _contacts[senderHex]?.displayName ?? senderHex.substring(0, 8);
      _postAndroidNotification(senderName, '📎 ${metadata.filename}', conversationId);
      _lastNotifiedAt[conversationId] = DateTime.now();
    }
    if (auto) _bulkCollectStart(tag);
  }

  /// Whether [mime] is an image of a group or channel.
  bool _imageOfMany(String conv, String? mime) =>
      (mime ?? '').startsWith('image/') &&
      (_groups.containsKey(conv) || _channels.containsKey(conv));

  /// What applies in [conv] for automatic loading (§9.4): the device's
  /// settings, where the chat does not deviate.
  MediaSettings _autoLoadOf(String conv) =>
      _mediaSettings.forChat(conversations[conv]?.autoLoad);

  /// Whether a file of [size] bytes announced in [conv] is fetched by itself
  /// (§9.4 "Automatic loading"). The chat's `allow_downloads` (§21.5.4) stops
  /// it too, except for an image of a group or channel.
  bool _loadsByItself(String conv, String? mime, int size) =>
      (_imageOfMany(conv, mime) ||
          (conversations[conv]?.config.allowDownloads ?? true)) &&
      _autoLoadOf(conv).shouldAutoDownload(mime, size, metered: _meteredNow);

  /// The connection counts as metered (§5.3): what the node read at its last
  /// edge; unread counts as metered on a phone, as for the cover stream.
  bool get _meteredNow =>
      NetworkKind.instance.metered ?? (Platform.isAndroid || Platform.isIOS);

  /// Starts (or restarts) collecting the object of [tag] from the holders
  /// its announcement names. `false` without an entry or a mailbox.
  ///
  /// A lane 2 announcement names no holder yet: then the recipient asks
  /// the sender for the stream (§17.6, `_streamAsk`) — unless [ask] is
  /// false (a restart: the sender's window has passed, the holder list
  /// comes by itself) — and the collection starts when the holders do.
  bool _bulkCollectStart(String tag, {bool ask = true}) {
    final e = _bulkIncoming[tag];
    final p = myceliumMailbox;
    if (e == null || p == null) return false;
    final a = bulkAnnounceUnpack(hexToBytes(e['announce'] as String));
    if (a == null) return false;
    final conversationId = e['conv'] as String;
    final msgId = e['msg'] as String;
    if (a.holders.isEmpty) {
      return _isCopy(e) ? _copyWait(tag, e) : _streamAsk(tag, e, ask: ask);
    }
    final msg = _bulkMessage(conversationId, msgId);
    if (msg != null && msg.mediaState != MediaDownloadState.downloading) {
      msg.mediaState = MediaDownloadState.downloading;
      persistMessage(conversationId, msg);
      onStateChanged?.call();
    }
    e['started'] = true;
    _bulkIncomingPut(tag, e);
    final parts = mycelium.stripeNumber(a.length);
    _transferProgress(conversationId, msgId, TransferPhase.collecting, 0,
        total: parts);
    final t = p.bulkCollect(
      transferKey: a.transferKey,
      length: a.length,
      sha256: a.sha256,
      holders: a.holders,
      onObject: (t, o) => bulkObjectArrived(t, o),
      onFailure: (t, why) => bulkCollectionFailed(t, why),
      onStalled: (t, why) => bulkCollectionStalled(t, why),
      // S437 N-05: [held] = the pieces kept, counted in stripes of seven
      // (`OnBulkProgress`), not the complete stripes only.
      progress: (t, held, stripes) => _transferProgress(conversationId,
          msgId, TransferPhase.collecting, held * 100 ~/ stripes,
          done: held, total: stripes),
      // Lane 2 fell back: what the stream already opened lies on this
      // identity's disk (kept at the give-up, S407-N4) and is taken there.
      // `TTL_media` runs from the announcement, also across a restart — the
      // collector keeps no time of its own (S401).
      started: DateTime.fromMillisecondsSinceEpoch(
          (e['at'] as int?) ?? DateTime.now().millisecondsSinceEpoch),
    );
    final kept = p.bulkCollector.status(t);
    _log.info('[E2E media-mass-collect] msgId=${msgId.substring(0, 8)} '
        'holders=${a.holders.length} length=${a.length} '
        'kept=${kept?.complete ?? 0} of ${kept?.stripes ?? 0} stripe(s)');
    return true;
  }

  /// The object of [tag] is assembled and matches the SHA-256 of the
  /// announcement (mycelium checked it). `false` if this identity does not
  /// know [tag] (any more) — the entry went while the collection ran.
  bool bulkObjectArrived(Uint8List tag, Uint8List object) {
    final key = tagHex(tag);
    final e = _bulkIncoming[key];
    if (e == null || _disposed) return false;
    // S422: an attachment bundle of the initial reconciliation from an own
    // device (`cleona_service_reconcile.dart`) — no message, no receipt.
    if (reconcileBundleArrived(key, e, object)) return true;
    final conversationId = e['conv'] as String;
    final msgId = e['msg'] as String;
    final msg = _bulkMessage(conversationId, msgId);
    final mime = (e['mime'] as String?) ?? '';

    // Voice: the object is the VoicePayload wrapper, as on lane 1.
    var data = object;
    if (mime.startsWith('audio/')) {
      try {
        final voice = proto.VoicePayload.fromBuffer(object);
        if (voice.audioData.isNotEmpty) {
          data = Uint8List.fromList(voice.audioData);
          if (msg != null &&
              msg.transcriptText == null &&
              voice.transcriptText.isNotEmpty) {
            msg.transcriptText = voice.transcriptText;
            msg.transcriptLanguage = voice.transcriptLanguage;
            msg.transcriptConfidence = voice.transcriptConfidence.toDouble();
          }
        }
      } catch (_) {/* raw audio bytes */}
    }
    final mediaDir = Directory('$profileDir/media');
    if (!mediaDir.existsSync()) mediaDir.createSync(recursive: true);
    final filename = (msg?.filename?.isNotEmpty ?? false)
        ? msg!.filename!
        : 'file_$msgId';
    final savePath = CleonaService._uniqueMediaPath(mediaDir.path, filename);
    MediaStore.instance.writeBytes(savePath, data); // encrypted (S362)
    if (msg != null) {
      msg.filePath = savePath;
      msg.fileSize = data.length;
      msg.mediaState = MediaDownloadState.completed;
      msg.requestAgain = false; // S437 N-10
      if (mime.startsWith('image/') &&
          msg.thumbnailBase64 == null &&
          data.length <= 100 * 1024) {
        msg.thumbnailBase64 = base64Encode(data);
      }
      persistMessage(conversationId, msg);
      _saveConversations();
      if (mime.startsWith('audio/') &&
          (msg.transcriptText == null || msg.transcriptText!.isEmpty)) {
        _voiceTranscription?.enqueueTranscription(
            messageId: msgId, audioFilePath: savePath);
      }
    }
    final parts = mycelium.stripeNumber(object.length);
    _transferProgress(conversationId, msgId, TransferPhase.collecting, 100,
        done: parts, total: parts);
    _transferProgressEnd(msgId);
    _bulkReceiptsSend(e);
    // Before the entry goes: `K_T` and the holders stand only there (§9.4
    // "A file on several own devices").
    _ownCopyOwe(key, e, object, savePath, stored: identical(data, object));
    _bulkIncomingRemove(key);
    onStateChanged?.call();
    _log.info('[E2E media-mass-recv-done] msgId=${msgId.substring(0, 8)} '
        'bytes=${data.length} path=$savePath');
    return true;
  }

  /// Q1: holds back the mycelium receipt of a lane 3 announcement until
  /// its object decodes. Synchronous and before the app sees the inbound
  /// (`Messages.receiptLater`, asked by `_receiptLater`, which read [f] from
  /// [e]); `false` for everything else.
  bool _bulkReceiptLater(mycelium.Inbound e, proto.ApplicationFrame f) {
    if (f.messageType != proto.MessageType.MT_MEDIA_ANNOUNCE) return false;
    final msgId = bytesToHex(Uint8List.fromList(f.messageId));
    final conversationId = f.groupId.isNotEmpty
        ? bytesToHex(Uint8List.fromList(f.groupId))
        : bytesToHex(Uint8List.fromList(f.senderUserId));
    // Already decoded: this copy is the second chance for a lost receipt.
    if (_bulkMessage(conversationId, msgId)?.mediaState ==
        MediaDownloadState.completed) {
      return false;
    }
    final receipt = bytesToHex(e.identifier);
    for (final x in _bulkIncoming.entries) {
      if (x.value['msg'] != msgId) continue;
      x.value['receipt'] = receipt;
      _bulkIncomingPut(x.key, x.value);
      return true;
    }
    _bulkReceiptsHeld[msgId] = receipt; // taken over by the announcement
    while (_bulkReceiptsHeld.length > _kTransferProgressAtMost) {
      _bulkReceiptsHeld.remove(_bulkReceiptsHeld.keys.first);
    }
    return true;
  }

  /// Sends the receipts held back for entry [e]: the mycelium 0x11 (§9.2)
  /// and the app's DELIVERY_RECEIPT — both only now, after decoding; to a peer
  /// that reads the display mark the 0x11 alone says both (§21.5.5).
  void _bulkReceiptsSend(Map<String, dynamic> e) {
    bool? mark;
    final from = e['from'] as String;
    final msgId = e['msg'] as String;
    if (e[kOwnListKey] == true) {
      // §9.4: the own device that wrote this list decoded the object first
      // and has acknowledged it.
      _log.info('[E2E media-copy-done] msgId=${msgId.substring(0, 8)}: '
          'acknowledged by another own device, not here');
      return;
    }
    final group = e['group'] as String?;
    final receipt = e['receipt'] as String?;
    final p = myceliumMailbox;
    final contact = _contacts[from];
    // A co-member who is no contact is a group pair (D-36): its 0x11 goes to
    // the pair's address, like every other packet of the pair — also while its
    // contact request waits for the decision here (§15.5; S477 R4).
    final pair = contact == null || contact.status == 'pending'
        ? p?.groupPairOrNull(from)?.address
        : null;
    if (receipt != null && p != null && (contact != null || pair != null)) {
      try {
        final address = pair ??
            _myceliumKnownAddress(p, contact!) ??
            addressFrom(contact!);
        final said = _displayMarkForFile(address, from, group);
        _receiptHeldGo(p, hexToBytes(receipt), address, null, said);
        mark = said; // it went
        _log.info('[E2E media-mass-receipt] msgId=${msgId.substring(0, 8)} '
            'receipt ${receipt.substring(0, 6)} sent after decoding (§9.4)');
      } on SeamError catch (x) {
        _log.warn('bulk: receipt for ${msgId.substring(0, 8)} not sent — $x');
      }
    } else {
      _log.warn('bulk: no held receipt for ${msgId.substring(0, 8)} '
          '(receipt ${receipt != null}, mailbox ${p != null}, contact '
          '${contact != null}, group pair ${pair != null})');
    }
    if (mark != null) return;
    _sendDeliveryReceipt(
      recipientUserId: hexToBytes(from),
      messageId: hexToBytes(msgId),
      groupId: group == null ? const <int>[] : hexToBytes(group),
    );
  }

  /// The collection of [tag] ended without an object — for good (D-34):
  /// every holder had nothing, `TTL_media` passed, it was displaced, or the
  /// rounds of `bulk_collect.dart` brought no new stripe. The file is
  /// `failed` with its reason here, and the sender is told
  /// (`MT_MEDIA_ABORT`), so both ends show the same reason (§9.4
  /// "Reasons"). `false` if this identity does not know [tag].
  bool bulkCollectionFailed(Uint8List tag, String why) {
    final key = tagHex(tag);
    final e = _bulkIncoming[key];
    if (e == null || _disposed) return false;
    // S422: an attachment bundle of the initial reconciliation failed.
    if (reconcileBundleFailed(key, e)) return true;
    // S437 N-10 (`cleona_service_image_again.dart`): the first failure asks
    // the sender once by itself for the stripes not on disk; a failure
    // after a request is `failed` and waits for the user's tap.
    if (_fileAskAgain(key, e, why)) return true;
    if (_fileAskPending(key, e, why)) return true;
    // §9.4: a failed mirror shows its reason on its device only.
    if (_isCopy(e)) return _copyFailed(key, e, why);
    final conversationId = e['conv'] as String;
    final msgId = e['msg'] as String;
    final (reason, complete, stripes) = _collectionFailureReason(why);
    if (_fileAskManual(key, e, why, reason, complete, stripes)) return true;
    _log.warn('[E2E media-mass-recv-failed] msgId=${msgId.substring(0, 8)} — $why');
    _bulkIncomingRemove(key);
    // The collector leaves what it opened on disk when a collection fails
    // (S407-N4: the D-34 request above goes on with it); here the transfer
    // ends for good, and its blocks go with the entry.
    myceliumMailbox?.bulkCollector.abandon(tag);
    final msg = _bulkMessage(conversationId, msgId);
    if (msg != null) {
      _mediaFail(msg, reason, why,
          detail: stripes > 0 ? '$complete/$stripes' : null);
    }
    _mediaAbortSend(e['from'] as String, key, reason,
        complete: complete, stripes: stripes, groupHex: e['group'] as String?);
    return true;
  }

  /// The reason of §9.4 for a failure text of `bulk_collect.dart`, with the
  /// stripe counts where the text names them ("x of y stripes").
  (FailureReason, int, int) _collectionFailureReason(String why) {
    if (why.startsWith('none of the') || why.startsWith('expired')) {
      return (FailureReason.holdersGone, 0, 0);
    }
    final m = RegExp(r'(\d+) of (\d+) stripes').firstMatch(why);
    if (m == null) return (FailureReason.incomplete, 0, 0);
    final x = int.parse(m.group(1)!), y = int.parse(m.group(2)!);
    // "abandoned — m of y stripes below 7 pieces" names the MISSING ones.
    return (FailureReason.incomplete, why.startsWith('abandoned') ? y - x : x, y);
  }

  /// The user asks for an announced lane 3 object (click on the bubble).
  /// `null` if [messageId] is no lane 3 announcement of this identity.
  ///
  /// S437 N-10: a file that failed after a request waits for this tap —
  /// it sends exactly one request to the sender instead.
  bool? _bulkAcceptDownload(String messageId) {
    for (final e in _bulkIncoming.entries) {
      if (e.value['msg'] != messageId) continue;
      if (_isCopy(e.value)) _copyTapped(e.key, e.value);
      if (_copyTapAsks(e.value)) e.value[kAskManualKey] = true;
      if (e.value[kAskManualKey] == true) {
        return _fileAskAgain(e.key, e.value, '', tap: true);
      }
      return _bulkCollectStart(e.key);
    }
    return null;
  }

  /// An incoming file that still waits (`announced`, `downloading`) but has
  /// no lane 2/3 entry any more — the area was damaged, or the entry was
  /// displaced by the bound [_kBulkIncomingAtMost] — can never be collected:
  /// `K_T` and the holders lived only in that entry. It is `failed` with its
  /// reason (§9.3, §9.4 "Reasons", D-34), never offered for a fetch on
  /// request (S399 P2-7). Runs once per attach, after [_bulkResume].
  void _bulkOrphansFail() {
    final waiting = <String>{
      for (final e in _bulkIncoming.values) e['msg'] as String,
    };
    ensureAllLoaded();
    var failed = 0;
    for (final conv in conversations.values) {
      for (final msg in conv.messages.toList()) {
        if (msg.isOutgoing || waiting.contains(msg.id)) continue;
        if (msg.mediaState != MediaDownloadState.announced &&
            msg.mediaState != MediaDownloadState.downloading) {
          continue;
        }
        _mediaFail(msg, FailureReason.holdersGone,
            'no lane 2/3 entry any more — the file cannot be collected');
        failed++;
      }
    }
    if (failed > 0) {
      _log.info('bulk: $failed waiting file(s) without an entry are failed');
    }
  }

  /// At the attach of the mailbox: the announced objects of the last run
  /// come back; every collection that was running is handed to the
  /// delivery layer again — it remembers none itself (S401), and asking now
  /// is the start edge of §8.2. Older than `TTL_media`: gone at every
  /// holder, the entry goes. Opened blocks of a transfer this store no
  /// longer knows go too: the store is the one source for what is open.
  void _bulkResume() {
    final Map<String, Map<String, dynamic>> all;
    try {
      all = store.loadArea(kBulkIncomingArea);
    } catch (e) {
      _log.warn('bulk: announced objects not loaded — $e');
      return;
    }
    final limit = DateTime.now()
        .subtract(kTtlMedia)
        .millisecondsSinceEpoch;
    final entries = all.entries.toList()
      ..sort((x, y) =>
          ((x.value['at'] as int?) ?? 0).compareTo((y.value['at'] as int?) ?? 0));
    _bulkIncoming.clear();
    for (final e in entries) {
      if (((e.value['at'] as int?) ?? 0) < limit) {
        // Gone at every holder (§9.4): failed, not silently forgotten.
        _bulkIncomingRemove(e.key);
        final msg =
            _bulkMessage(e.value['conv'] as String, e.value['msg'] as String);
        if (msg != null && msg.mediaState != MediaDownloadState.completed) {
          _mediaFail(msg, FailureReason.holdersGone, 'older than TTL_media');
        }
        continue;
      }
      _bulkIncoming[e.key] = e.value;
    }
    myceliumMailbox?.bulkCollector.keepOnly(_bulkIncoming.keys.map(hexToBytes));
    var resumed = 0;
    for (final e in _bulkIncoming.entries.toList()) {
      // S437 N-10: a file that waits for the user's tap is not collected
      // again by itself.
      if (e.value['started'] == true &&
          e.value[kAskManualKey] != true &&
          _bulkCollectStart(e.key, ask: false)) {
        resumed++;
      }
    }
    if (_bulkIncoming.isNotEmpty) {
      _log.info('bulk: ${_bulkIncoming.length} announced object(s), '
          '$resumed collection(s) resumed');
    }
    _bulkOrphansFail();
    // The sender's half (S398-W1): what this identity was placing or
    // announcing when the last run ended goes on (§9.4 "The rest goes into
    // the network").
    _mediaSentLoad();
    // S469 V-1: first what the last run stored but never handed to a lane —
    // a file among it gets its sender record before the lines are judged.
    _mediaPreparedResume();
    _transferResume();
    // S398-W5: the waiting lines of the last run move on (§9.4 "Nothing
    // overtakes a file").
    _fileOrderResume();
    unawaited(_ownCopyRun()); // files owed to the other own devices (§9.4)
  }

  UiMessage? _bulkMessage(String conversationId, String msgId) {
    final conv = conversations[conversationId];
    if (conv == null) return null;
    ensureLoaded(conversationId);
    for (final m in conv.messages) {
      if (m.id == msgId) return m;
    }
    return null;
  }

  void _bulkIncomingPut(String tag, Map<String, dynamic> e) {
    _bulkIncoming[tag] = e;
    try {
      store.putEntry(kBulkIncomingArea, tag, e);
    } catch (x) {
      _log.warn('bulk: entry ${tag.substring(0, 8)} not stored — $x');
    }
    while (_bulkIncoming.length > _kBulkIncomingAtMost) {
      final old = _bulkIncoming.keys.first;
      _bulkIncomingDisplaced(old, _bulkIncoming[old]!);
    }
  }

  /// S399 O-2: the bound of §20.2 displaced the entry of [tag] — the oldest.
  /// `K_T` and the holders lived only in [e], so the file can never be
  /// collected: it is `failed` with its reason now, not left `announced`
  /// until the next start, and the sender is told (`MT_MEDIA_ABORT`), so
  /// both ends show the same reason (§9.3, §9.4 "Reasons"). Nothing is sent
  /// again. The reason is `holdersGone` ("holders gone or expired"): of the
  /// seven of §9.4 it is the one the entry's end comes closest to — it
  /// expired here, displaced as the oldest — and the one the start gives the
  /// same file when it finds it without an entry ([_bulkOrphansFail]).
  void _bulkIncomingDisplaced(String tag, Map<String, dynamic> e) {
    final msgId = e['msg'] as String?;
    final conversationId = e['conv'] as String?;
    _log.warn('[E2E media-mass-displaced] msgId=${msgId?.substring(0, 8)} — '
        'displaced by the bound of $_kBulkIncomingAtMost waiting files');
    // Entry first: the collector's failure callback below finds nothing and
    // does not fail the file a second time.
    _bulkIncomingRemove(tag);
    myceliumMailbox?.bulkCollector.abandon(hexToBytes(tag));
    final msg = conversationId == null || msgId == null
        ? null
        : _bulkMessage(conversationId, msgId);
    if (msg != null &&
        msg.mediaState != MediaDownloadState.completed &&
        msg.mediaState != MediaDownloadState.failed) {
      _mediaFail(msg, FailureReason.holdersGone,
          'displaced by the bound of $_kBulkIncomingAtMost waiting files');
    } else if (msg != null && msg.requestAgain) {
      // S437 N-10: without its entry a tap could ask for nothing.
      msg.requestAgain = false;
      persistMessage(msg.conversationId, msg);
      onStateChanged?.call();
    }
    final from = e['from'] as String?;
    if (from != null && !_isCopy(e)) { // a mirror sends no abort (§9.4)
      _mediaAbortSend(from, tag, FailureReason.holdersGone,
          groupHex: e['group'] as String?);
    }
  }

  /// Probe access to the bound of [_kBulkIncomingAtMost] (S399 O-2): puts
  /// an entry through the same path an announcement takes.
  @visibleForTesting
  void bulkIncomingPutForTesting(String tag, Map<String, dynamic> e) =>
      _bulkIncomingPut(tag, e);

  @visibleForTesting
  int get bulkIncomingAtMostForTesting => _kBulkIncomingAtMost;

  void _bulkIncomingRemove(String tag) {
    _bulkIncoming.remove(tag);
    try {
      store.removeEntry(kBulkIncomingArea, tag);
    } catch (x) {
      _log.warn('bulk: entry ${tag.substring(0, 8)} not removed — $x');
    }
  }
}
