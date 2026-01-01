// S469 V-1 — an own media message is stored together with its send order
// (v4_2 §9.1 `resting` = "created, not yet sent", §9.3, §21.7).
//
// A media message is stored and shown at once; its transcription (a voice
// message, seconds) or its preview image comes next, and only then is it
// handed to a lane (§9.4). Until S469 nothing on disk said in between that
// the message is still to be sent: a process that ended there left it
// `resting` for good — shown to the user as on its way, held by nobody.
//
// THE SEND ORDER. `sendMediaMessage` writes an entry in [kMediaPreparedArea]
// BEFORE the message itself. The entry goes as soon as something else holds
// the message durably: the delivery history, the outbound compartment or a
// waiting line (lane 1), the sender record (lanes 2 and 3) — or when the
// message is `failed` or deleted.
//
// RESUMED at the attach of the mailbox and at the edges of §8.2
// ([_mediaPreparedResume]) — no clock. A resumed message goes under its own
// identifier, without a transcript (the recipient transcribes, §21.7
// "receiver fallback") and without a computed preview: the step that may
// have ended the last run is not repeated, so no run can end in a loop.
//
// NEVER TWICE. The entry goes after the hand-over, so a process can end
// between the two. What the last run already handed over is therefore asked
// where it lies ([_mediaTaken], [_mediaLegTaken], [_mediaPostTaken]), in a
// group per leg; the leg identifiers are stored before the first leg leaves.

part of 'cleona_service.dart';

/// Own media messages stored and shown but not yet held by a lane, keyed by
/// message id.
const String kMediaPreparedArea = 'media_prepared';

extension CleonaServiceMediaPrepared on CleonaService {
  void _mediaPreparedPut(UiMessage msg, {required bool consent}) {
    try {
      store.putEntry(kMediaPreparedArea, msg.id, {
        'conv': msg.conversationId,
        'consent': consent,
        'at': msg.timestamp.millisecondsSinceEpoch,
      });
    } catch (x) {
      _log.warn('media: send order ${msg.id.substring(0, 8)} not stored — $x');
    }
  }

  /// The message [id] is held by its lane, `failed` or gone: its send order
  /// goes. In a stopped service it stays — what a stopping service answers
  /// is no outcome, and the next attach asks again.
  void _mediaPreparedDone(String id) {
    _mediaPreparing.remove(id);
    if (_disposed) return;
    try {
      store.removeEntry(kMediaPreparedArea, id);
    } catch (x) {
      _log.warn('media: send order ${id.substring(0, 8)} not removed — $x');
    }
  }

  /// At the attach and at every edge of §8.2: what an earlier run stored but
  /// did not hand to a lane is sent, in writing order, one after another.
  void _mediaPreparedResume() {
    if (_disposed || _reducedMode || myceliumMailbox == null) return;
    final Map<String, Map<String, dynamic>> all;
    try {
      all = store.loadArea(kMediaPreparedArea);
    } catch (x) {
      _log.warn('media: send orders not loaded — $x');
      return;
    }
    final due = [
      for (final e in all.entries)
        if (!_mediaPreparing.contains(e.key)) e
    ]..sort((a, b) => ((a.value['at'] as int?) ?? 0)
        .compareTo((b.value['at'] as int?) ?? 0));
    if (due.isEmpty) return;
    // Marked all at once: the waiting lines must not judge a file whose
    // sender record is still to be written (`_fileOrderResume`).
    _mediaPreparing.addAll([for (final e in due) e.key]);
    unawaited(_mediaPreparedRun(due));
  }

  Future<void> _mediaPreparedRun(
      List<MapEntry<String, Map<String, dynamic>>> due) async {
    for (final e in due) {
      try {
        if (!_disposed) await _mediaPreparedSend(e.key, e.value);
      } catch (x) {
        // The send order stays; the next edge tries again.
        _log.warn('media: message ${e.key.substring(0, 8)} not resumed — $x');
      } finally {
        _mediaPreparing.remove(e.key);
      }
    }
  }

  Future<void> _mediaPreparedSend(String id, Map<String, dynamic> order) async {
    final msg = _bulkMessage(order['conv'] as String, id);
    // Deleted, or the last run ended before the message itself was stored.
    if (msg == null || _mediaTaken(msg)) return _mediaPreparedDone(id);
    final path = msg.filePath;
    final bytes = path == null ? null : MediaStore.instance.readAll(path);
    if (bytes == null || bytes.length != msg.fileSize) {
      _mediaFail(msg, FailureReason.senderGaveUp, 'the prepared file is gone');
      return _mediaPreparedDone(id);
    }
    // §16.2.2: the group may have gone into announcement mode meanwhile.
    if (_groups.containsKey(msg.conversationId) &&
        !_groupMayPost(msg.conversationId, identity.userIdHex)) {
      _mediaFail(msg, FailureReason.noRoute,
          'announcement mode, this identity is a member');
      return _mediaPreparedDone(id);
    }
    _log.info('[E2E media-prepared-resume] msgId=${id.substring(0, 8)} '
        'size=${bytes.length} — the last run ended before it was sent');
    await _mediaDispatch(msg, bytes,
        consent: order['consent'] == true, resumed: true);
  }

  // ── What the last run already handed over ─────────────────────────────

  /// Whether nothing of [msg] is left to send. A group or channel post
  /// (lane 1) is asked per leg instead ([_mediaLegTaken]).
  bool _mediaTaken(UiMessage msg) {
    if (store.loadAreaPrefix(kMediaOutgoingArea, msg.id).containsKey(msg.id) ||
        mediaInNetwork(msg.id) != null) {
      return true;
    }
    if (msg.postId != null) {
      // Closed as a whole, before any leg was drawn.
      return msg.status == MessageStatus.failed && msg.fanoutLegs.isEmpty;
    }
    return msg.status != MessageStatus.resting ||
        _mediaWireTaken(msg.conversationId, msg.id);
  }

  /// Whether the leg [wire] of [msg] to [memberHex] has left this service —
  /// receipted, given up, or held for sending. A failed leg is the user's to
  /// retry (§9.3), not the resume's.
  bool _mediaLegTaken(UiMessage msg, String memberHex, String wire) =>
      msg.deliveredBy.contains(memberHex) ||
      msg.legFailedBy.contains(memberHex) ||
      _mediaWireTaken(memberHex, wire);

  /// Whether the outbound compartment, a waiting line or the delivery
  /// history holds a media message under the wire identifier [wire].
  bool _mediaWireTaken(String partyHex, String wire) {
    if (localOutbox.lookup(wire) != null) return true;
    _fileOrderEnsureLoaded();
    if (_fileOrderWaiting.contains(wire)) return true;
    final p = myceliumMailbox;
    final address = p?.contactOrNull(partyHex)?.address ??
        p?.groupPairOrNull(partyHex)?.address;
    if (p == null || address == null) return false;
    for (final e in p.historyFor(address).entries.reversed) {
      // A closed entry keeps no content; its outcome stands at the message.
      if (!e.outgoing || e.content.isEmpty) continue;
      final proto.ApplicationFrame frame;
      try {
        frame = proto.ApplicationFrame.fromBuffer(e.content);
      } catch (_) {
        continue;
      }
      if (frame.messageType == proto.MessageType.MT_MEDIA_INLINE &&
          bytesToHex(Uint8List.fromList(frame.messageId)) == wire) {
        return true;
      }
    }
    return false;
  }

  /// Whether the post [msg] on the shared key (§16.2.5) was sealed and kept:
  /// its entry still waits for its placing, or it is placed.
  bool _mediaPostTaken(UiMessage msg) =>
      msg.sharedKey &&
      (msg.status != MessageStatus.resting ||
          store
              .loadArea(kSharedKeyOutArea)
              .values
              .any((row) => row['msg'] == msg.id));

  /// The members of [gid] served on pairwise legs beside the shared key —
  /// the answer [CleonaServiceSharedKeyPost._skServe] gives for a post.
  Set<String> _skPairwiseMembers(String gid) {
    final s = _sk(gid);
    final served = s == null ? const <String>{} : _skServed(s);
    return {
      for (final hex in _skRoles(gid).keys)
        if (hex != identity.userIdHex && !served.contains(hex)) hex
    };
  }
}
