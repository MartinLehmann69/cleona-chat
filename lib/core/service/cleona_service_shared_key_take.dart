// §16.2.5 (S407 channel step 2) — an entry coming in on the shared key, by
// nudge or by collection, and the collection itself.
//
// Collection runs at start, on a network change and when the user opens the
// group or channel — never on a clock (§5.4): a member that is itself a
// keeper on its newest list first takes from its own keeper store; then it
// asks the first keeper on its newest list that answers for the channel
// values of the days it still lacks (today's and those of the last 7 days
// not yet closed), and after a "same" the next one once (F-10 a,
// `mycelium/lib/channel_collect_order.dart`).
//
// Check (step 5): decrypt, check the signature against the author's key and
// the author's right to post (§16.2.2), take the post once by its
// identifier. An entry that fails is refused, enters the state root and is
// never fetched again.

part of 'cleona_service.dart';

extension CleonaServiceSharedKeyTake on CleonaService {
  /// The attach of the mailbox: the nudge sink of this identity, and the
  /// start edge.
  void _skAttach(mycelium.Mailbox p) {
    HostChannel.of(p.host.node).onNudge[p] = _skNudge;
    unawaited(_skEdge(reason: 'start'));
    unawaited(_capabilityNoticesDue());
    // §18.1.5: copies owed since the last start (release, holder) go out.
    unawaited(_calendarCopy.reconcile());
  }

  /// An edge (start, network change): what is not placed goes out again,
  /// and every group or channel on the shared key is collected.
  Future<void> _skEdge({required String reason}) async {
    if (sharedKeyOff) return;
    _skLoadAll();
    await _skOutResume();
    // S457 measurement M-4/M-5/M-8 (beta only): the packets of the whole
    // edge at this device, over every group and channel it collects.
    final mb = myceliumMailbox;
    final count = mb == null ? null : HostChannel.of(mb.host.node).count;
    final mark = 'edge $reason ${identity.userIdHex}';
    count?.mark(mark);
    final runs = [
      for (final s in _sharedKeys.values.toList())
        if (s.generations.isNotEmpty) _skCollect(s.gid, reason: reason)
    ];
    await Future.wait(runs);
    final line = count?.since(mark);
    if (line != null && runs.isNotEmpty) {
      _log.info('shared key edge ($reason): ${runs.length} group(s)/channel(s) '
          'collected — $line (S457 M-8; computed 4 per group and edge when '
          'the state roots agree — two keepers say "same", §5.6)');
    }
  }

  /// An edge of §8.2 that collects nothing on the shared key (application
  /// opened, new neighbour; §16.2.5 step 4 collects only at start, network
  /// change and when the group is opened): what is not placed goes out
  /// again (§16.2.5 "Delivery state", §9.3). Without a resting post the
  /// edge sends nothing; a post whose deposit still runs is not deposited
  /// a second time (`_skDepositing`).
  Future<void> sharedKeyResendEdge() async {
    if (sharedKeyOff) return;
    _skLoadAll();
    await _skOutResume();
  }

  void _skNudge(String fromHex, Uint8List entry) {
    if (sharedKeyOff) return;
    final head = centry.EntryHead.of(entry);
    if (head == null) return;
    _skLoadAll();
    for (final s in _sharedKeys.values) {
      final g = s.byHead(head.generation, head.generationId);
      if (g == null) continue;
      unawaited(_skTake(s, g, entry));
      return;
    }
    _log.info('shared key nudge from ${_skShort(fromHex)}: a generation this '
        'device does not hold — it collects when it has the keys');
  }

  /// Collects [gid] from its keepers (§16.2.5 step 4). One run at a time:
  /// asked for while a run of [gid] goes on — whose list may predate what
  /// this request is for (an object the nudge just named) —, it is not
  /// dropped but marked, and ONE more run starts when the running one ends,
  /// with every object asked for meanwhile. The returned future completes
  /// when the run that serves this request has ended.
  Future<void> _skCollect(String gid,
      {required String reason, String? object, Set<String>? objects}) {
    // A reader of a public channel (§16.3): a tombstone ends collecting, a
    // newer directory entry brings its reading material — read here, at the
    // edge, never on a clock.
    if (!sharedKeyOff && !_skReaderEdge(gid)) return Future.value();
    final s = _sk(gid);
    final p = myceliumMailbox;
    if (s == null || p == null || sharedKeyOff) return Future.value();
    final asked = {...?objects, ?object};
    if (!_skCollecting.add(gid)) {
      final mark = _skCollectAgain[gid];
      if (mark != null) {
        mark.objects.addAll(asked);
        return mark.done.future;
      }
      final again = (reason: reason, objects: asked, done: Completer<void>());
      _skCollectAgain[gid] = again;
      _log.info('shared key ${_skShort(gid)}: collection ($reason) waits for '
          'the running one — one more run after it');
      return again.done.future;
    }
    return _skCollectRun(s, p, reason, asked).whenComplete(() {
      _skCollecting.remove(gid);
      final again = _skCollectAgain.remove(gid);
      if (again != null) {
        unawaited(_skCollect(gid,
                reason: '${again.reason}, after the running one',
                objects: again.objects)
            .whenComplete(again.done.complete));
      }
    });
  }

  Future<void> _skCollectRun(SharedKeyState s, mycelium.Mailbox p,
      String reason, Set<String> objects) async {
    final gid = s.gid;
    try {
      final keepers = _skKeepers(s);
      if (keepers.isEmpty) return;
      // Whether this run met no fixed neighbour relay; `null` while no
      // generation was asked.
      bool? noRelay;
      final today = _skToday();
      final c = HostChannel.of(p.host.node).collector;
      for (final g in s.generations.values.toList()) {
        final values = <({Uint8List value, Uint8List collectPk, Uint8List collectSk})>[];
        for (var d = today - chain.kKeepDays; d <= today; d++) {
          if (g.dayKey(d) == null && !g.stepFloor.containsKey(d)) continue;
          final v = g.value(d);
          final vh = chain.hexOf(v);
          if (s.closed.contains(vh) && objects.isEmpty) continue;
          s.valueDay[vh] = d;
          final pair = g.collect(d);
          values.add((value: v, collectPk: pair.publicKey, collectSk: pair.secretKey));
        }
        if (values.isEmpty) continue;
        final heldOrRefused = <String>{
          for (final v in values) ...?s.held[chain.hexOf(v.value)]
        };
        // S457 measurement M-4/M-5 (beta only): the packets of this pass at
        // this device; passes of other groups at the same edge run in
        // parallel and count here too.
        final mark = 'collect $gid ${g.number} $reason';
        HostChannel.of(p.host.node).count.mark(mark);
        final end = await c.collect((
          generationPk: g.generationPk,
          values: values,
          heldOrRefused: heldOrRefused,
          wanted: (hash, kind) => kind != centry.kEntryObject ||
              objects.contains(hash) ||
              _skObjectWanted(s, hash),
        ), keepers, (value, entry) => unawaited(_skTake(s, g, entry)));
        noRelay = (noRelay ?? false) || end.noRelay;
        // A day is closed once a collection after its end ended "same" — the
        // second keeper's "same", or the first's when no other answered; a
        // list after a first "same" leaves it open (F-10 a).
        if (end.same) {
          for (final v in values) {
            final d = s.valueDay[chain.hexOf(v.value)] ?? today;
            if (d < today) s.closed.add(chain.hexOf(v.value));
          }
        }
        // Measurement S447 N-4: the generation in the line.
        _log.info('shared key ${_skShort(gid)}: collected ($reason, '
            'gen ${g.number}) — '
            '${end.noRelay ? 'no fixed neighbour relays' : end.keeper == null ? 'no keeper answered' : end.same ? 'same' : '${end.got} entr(ies)'}'
            '${end.keeper == null ? '' : ' at ${end.keeper}'}'
            '${objects.isEmpty ? '' : ', ${objects.length} object(s) asked'}');
        final counted = HostChannel.of(p.host.node).count.since(mark);
        if (counted != null) {
          _log.info('shared key ${_skShort(gid)}: collection ($reason, gen '
              '${g.number}, ${values.length} value(s)) — $counted (S457 M-4/M-5; '
              'computed: same roots 4 directly, 8 in the network through the '
              'fixed neighbour; after being off 4 directly, 8 through it, §5.6)');
        }
      }
      // A reader of a public channel (§16.3) sees in its chat when its last
      // collection found no fixed neighbour relay (§8.1).
      if (noRelay != null && s.directoryCounter != null) {
        final changed = noRelay
            ? _skCannotCollect.add(gid)
            : _skCannotCollect.remove(gid);
        if (changed) onStateChanged?.call();
      }
      await sharedKeyCollectHeld?.call(gid);
      _skSave(s);
    } catch (e) {
      _log.warn('shared key ${_skShort(gid)}: collection failed ($e)');
    }
  }

  /// An inline object is fetched now when its image may load (§9.4), or when
  /// it is not an image a post waits for.
  bool _skObjectWanted(SharedKeyState s, String hash) {
    final msgId = s.objects[hash];
    final load = _skLoadImages(s.gid);
    if (msgId == null) return load; // its post is not here yet
    return load || msgId.startsWith('!');
  }

  /// One entry: refused, or taken once.
  Future<void> _skTake(SharedKeyState s, SharedGeneration g, Uint8List entry) async {
    final head = centry.EntryHead.of(entry);
    if (head == null) return;
    final value = chain.hexOf(g.value(head.day));
    final hash = chain.hexOf(chain.entryHash(entry));
    if (s.held[value]?.contains(hash) ?? false) return; // taken once
    _skHeld(s, value, head.day, hash);
    final step = g.stepKey(head.day, head.step);
    final body = step == null ? null : centry.entryOpen(entry, step);
    if (body == null) {
      _skSave(s);
      _log.info('shared key ${_skShort(s.gid)}: entry ${hash.substring(0, 8)} '
          'does not open (before the joining, or altered) — refused');
      return;
    }
    if (head.kind == centry.kEntryObject) {
      _skSave(s);
      await _skObjectArrived(s, hash, body);
      return;
    }
    final proto.SharedKeyPost post;
    final proto.ApplicationFrame frame;
    try {
      post = proto.SharedKeyPost.fromBuffer(body);
      frame = proto.ApplicationFrame.fromBuffer(post.frame);
    } catch (_) {
      _skSave(s);
      return;
    }
    final author = bytesToHex(Uint8List.fromList(frame.senderUserId));
    final signed = Uint8List.fromList(
        [..._kSkPostDomain, ...head.toBytes(), ...post.frame]);
    final public = _skPublic(s.gid);
    // §16.2.5 step 5: in a public channel against the author key the post
    // carries and that key's certificate under the generation public key
    // (for a reader: that of the directory entry); the post names the
    // channel as its sender — a reader learns that the channel posted, not
    // which of its operators did (§16.3 "Posting"). Elsewhere against the
    // author's identity key and its right to post (§16.2.2).
    final bool holds;
    // §16.2.5 step 5 (D-152): the signature holds and only the right to
    // post fails, while the post names a newer epoch than this member holds.
    var waits = false;
    if (public) {
      holds = _skPublicPostHolds(g, s.gid, head, post, frame);
    } else {
      final pk = _skMemberEdPk(s.gid, author);
      final signs = pk != null &&
          chain.verifies(signed, Uint8List.fromList(post.signature), pk);
      holds = signs && _skMayPost(s.gid, author);
      if (signs && !holds) {
        final w = _skPostWaits(s, value, hash, author, frame);
        if (w == null) {
          _skSave(s); // beyond the bound: not in the state root
          return;
        }
        waits = w;
      }
    }
    if (waits && bytesToHex(Uint8List.fromList(frame.groupId)) == s.gid) {
      // It entered the state root as held (above) and goes to the receive
      // path, whose check of the right to post keeps it waiting
      // (`_roleRefused`). Nothing of it is taken here before that check
      // lets it pass: no step, no keeper list, no named author key.
      _skSave(s);
      if (post.objects.isNotEmpty) {
        await _skPostWithObject(s, frame, chain.hexOf(post.objects.first));
        return;
      }
      await _skDispatch(s, frame);
      return;
    }
    if (!holds || bytesToHex(Uint8List.fromList(frame.groupId)) != s.gid) {
      _skSave(s);
      _log.warn('shared key ${_skShort(s.gid)}: entry ${hash.substring(0, 8)} '
          'from ${_skShort(author)} — signature or right to post does not hold, '
          'refused');
      return;
    }
    g.seen(head.day, head.step);
    if (post.keepers.isNotEmpty && post.keepersVersion > s.keepersVersion) {
      s
        ..keepers = [for (final k in post.keepers) Uint8List.fromList(k)]
        ..keepersVersion = post.keepersVersion;
    }
    if (!public && post.nextAuthorPk.length == 32 && _skRecords(s.gid)) {
      s.named[author] = bytesToHex(Uint8List.fromList(post.nextAuthorPk));
    }
    // §16.4 "Reports" (S446 K8c): the evidence-post reference of a post of
    // a public channel — what a report of it names. Only the post itself:
    // an edit or a deletion carries the identifier of the post it concerns
    // and must not take its place (S472 NEU-11).
    if (public && kEvidencePostKinds.contains(frame.messageType)) {
      s.postRefs[bytesToHex(Uint8List.fromList(frame.messageId))] =
          bytesToHex(SodiumFFI().sha256(entry));
    }
    _skSave(s);
    // The own post, collected back: by the identity in a group or a private
    // channel, by the own author key in a public channel.
    final own = public
        ? g.authorPk != null &&
            bytesToHex(g.authorPk!) ==
                bytesToHex(Uint8List.fromList(post.authorPk))
        : author == identity.userIdHex;
    if (own) return;
    if (post.objects.isNotEmpty) {
      await _skPostWithObject(s, frame, chain.hexOf(post.objects.first));
      return;
    }
    await _skDispatch(s, frame);
  }

  /// §16.2.5 step 5 (D-152): an entry whose signature holds and that fails
  /// only the right to post of [author]. `true`: it names a newer epoch
  /// than this member holds and waits ("enters the state root as held and
  /// waits as §16.2.2 provides"); `false`: refused as before; `null`: beyond
  /// the bound of [kRoleWaitAtMost] — it leaves the state root again and is
  /// fetched again with a later collection, nothing is refused for the
  /// bound. Only where the post's epoch is compared at all: a channel's
  /// owner and admins keep the complete list and check nothing against it
  /// ([_skDispatch]), a reader of a public channel holds no member state.
  bool? _skPostWaits(SharedKeyState s, String value, String hash,
      String author, proto.ApplicationFrame frame) {
    final ch = _channels[s.gid];
    if (ch != null && (!ch.roleView || ch.isPublic)) return false;
    final named = frame.groupMembershipEpoch.toInt();
    final held = _roleHeldEpoch(s.gid);
    if (held == null || named <= held) return false;
    if (_roleWaitingCount(s.gid, author) < kRoleWaitAtMost) return true;
    s.held[value]?.remove(hash);
    _log.info('shared key ${_skShort(s.gid)}: entry ${hash.substring(0, 8)} '
        'from ${_skShort(author)} names epoch $named, this member holds '
        '$held; $kRoleWaitAtMost of its frames wait already — not taken, '
        'collected again later (§16.2.5 step 5)');
    return null;
  }

  /// Hands the frame to the receive path as a pairwise leg would arrive —
  /// without a delivery identifier (this file keeps it once) and without a
  /// receipt (§16.2.3: no `delivered` per member, no read marks).
  Future<void> _skDispatch(SharedKeyState s, proto.ApplicationFrame frame) async {
    final ch = _channels[s.gid];
    // A post names the role state every member holds; owner and admins keep
    // the complete list and check nothing against it — nor does anyone in
    // a public channel, whose post names the channel as its sender: a
    // reader knows no role, and a resynchronisation has no one to ask.
    if (ch != null && (!ch.roleView || ch.isPublic)) {
      frame
        ..clearGroupMembershipEpoch()
        ..clearGroupMembershipHash();
    }
    await handleApplicationFrame(
      event: HarvestEvent.fromApplicationFrame(
        frame: frame,
        senderDeviceId: null,
        snapshot: SenderIdentitySnapshot(
          senderDeviceId: null,
          senderUserId: Uint8List.fromList(frame.senderUserId),
          outerSigStatus: OuterSigStatus.verified,
          verifiedDeviceEd25519Pk: null,
          verifiedDeviceMlDsaPk: null,
          newKeyDetectedForSenderUser: false,
          receivedAt: sharedKeyClock(),
        ),
      ),
      wasDirect: false,
      sharedKeyPost: true,
    );
  }

  // ── Inline objects (§9.4 "Automatic loading") ─────────────────────────

  /// A post naming an inline object. An image shows as not loaded until it
  /// is collected — at once unless the limit for images is 0, by a tap
  /// otherwise; any other object is collected at once and the post waits.
  Future<void> _skPostWithObject(
      SharedKeyState s, proto.ApplicationFrame frame, String objectHash) async {
    final kept = _skObjectBytes.remove(objectHash);
    if (kept != null) {
      frame.payload = kept;
      await _skDispatch(s, frame);
      return;
    }
    final meta = frame.hasContentMetadata() ? frame.contentMetadata : null;
    final image = meta?.mimeType.startsWith('image/') ?? false;
    final msgId = bytesToHex(Uint8List.fromList(frame.messageId));
    if (image) {
      final author = bytesToHex(Uint8List.fromList(frame.senderUserId));
      final msg = UiMessage(
        id: msgId,
        conversationId: s.gid,
        senderNodeIdHex: author,
        text: meta!.filename,
        timestamp: sharedKeyClock(),
        type: UiMessageType.image,
        status: MessageStatus.delivered,
        isOutgoing: false,
        mimeType: meta.mimeType,
        fileSize: meta.fileSize.toInt(),
        filename: meta.filename,
        thumbnailBase64: meta.thumbnail.isEmpty ? null : base64Encode(meta.thumbnail),
        mediaState: _skLoadImages(s.gid)
            ? MediaDownloadState.downloading
            : MediaDownloadState.announced,
        postId: frame.postId.isEmpty ? null : bytesToHex(Uint8List.fromList(frame.postId)),
      );
      _addMessageToConversation(s.gid, msg,
          isGroup: _groups.containsKey(s.gid), isChannel: _skIsChannel(s.gid));
      s.objects[objectHash] = msgId;
    } else {
      // '!' marks a post that waits for its object whatever the setting.
      s.objects[objectHash] = '!${bytesToHex(Uint8List.fromList(frame.writeToBuffer()))}';
    }
    _skSave(s);
    if (_skLoadImages(s.gid) || !image) {
      unawaited(_skCollect(s.gid, reason: 'inline object', object: objectHash));
    }
  }

  Future<void> _skObjectArrived(SharedKeyState s, String hash, Uint8List object) async {
    final waiting = s.objects.remove(hash);
    if (waiting == null) {
      // Its post is not here yet: kept in memory until it comes.
      _skObjectBytes[hash] = object;
      while (_skObjectBytes.length > 16) {
        _skObjectBytes.remove(_skObjectBytes.keys.first);
      }
      return;
    }
    _skSave(s);
    if (waiting.startsWith('!')) {
      final frame = proto.ApplicationFrame.fromBuffer(hexToBytes(waiting.substring(1)))
        ..payload = object;
      await _skDispatch(s, frame);
      return;
    }
    _skImageComplete(s.gid, waiting, object);
  }

  /// The image of a post shown as not loaded has arrived.
  void _skImageComplete(String gid, String msgId, Uint8List container) {
    ensureLoaded(gid);
    final msg = conversations[gid]?.messages.where((m) => m.id == msgId).firstOrNull;
    if (msg == null) return;
    final Uint8List bytes;
    try {
      bytes = mycelium.inlineObject(container);
    } catch (e) {
      _log.warn('shared key ${_skShort(gid)}: image ${_skShort(msgId)} broken ($e)');
      return;
    }
    final dir = Directory('$profileDir/media');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final path = CleonaService._uniqueMediaPath(
        dir.path, msg.filename?.isNotEmpty == true ? msg.filename! : 'file_$msgId');
    MediaStore.instance.writeBytes(path, bytes);
    msg
      ..filePath = path
      ..fileSize = bytes.length
      ..mediaState = MediaDownloadState.completed;
    msg.thumbnailBase64 ??= bytes.length <= 100 * 1024 ? base64Encode(bytes) : null;
    persistMessage(gid, msg);
    onStateChanged?.call();
  }

  /// A tap on an image shown as not loaded (§9.4): that one image is
  /// collected. `null` when [messageId] is no such image.
  Future<bool>? _skAcceptDownload(String conversationId, String messageId) {
    final s = _sk(conversationId);
    if (s == null) return null;
    final hash = s.objects.entries
        .where((e) => e.value == messageId)
        .map((e) => e.key)
        .firstOrNull;
    if (hash == null) return null;
    ensureLoaded(conversationId);
    final msg = conversations[conversationId]
        ?.messages
        .where((m) => m.id == messageId)
        .firstOrNull;
    if (msg != null) {
      msg.mediaState = MediaDownloadState.downloading;
      persistMessage(conversationId, msg);
      onStateChanged?.call();
    }
    return _skCollect(conversationId, reason: 'tap on an image', object: hash)
        .then((_) => !s.objects.containsKey(hash));
  }
}
