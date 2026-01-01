// A reaction to one of the user's own messages notifies — as Signal does it
// (owner S436 E-9 „f1 Alle Unterpuknte: so wie es Signal macht.“, S437 E-4; german-ok: owner quote
// evidence `mycelium/berichte/S436-F1-REAKTION-WIE-SIGNAL.md`).
//
// What notifies: a contact's or member's reaction to an own message — new or
// replacing the person's earlier one — in a direct chat and in a group. Never
// a reaction on someone else's message, never one of the user's own identity,
// never a removal. A private channel and a group whose reactions its owner
// counts (§16.2.4, §16.2.5) notify nothing (K-1): there nobody is shown who
// reacted; those reactions never reach this part (`_channelReactionReceived`).
//
// The gates are those of a message (§22.8): quiet hours and the master mute,
// L1 (the conversation on screen), L2 (notifications of the conversation off,
// a channel by default), L3 (the first collection: neither notified nor
// counted for the batch, E-5 — D-124 stays), L5 (foreground: the app rings,
// no system notification). L4 (2 s per conversation, messages and reactions
// together) only silences: a reaction within the 2 s still gets its line,
// without a second sound (E-1). One switch for all conversations, on by
// default, held on every own device (K-4, §14.7 Type 8).
//
// Each conversation has one reaction notification of its own beside its
// message notification (K-3): one line per reaction not yet seen. A removed
// reaction leaves its line silently; when none is left the notification goes
// (E-3). Opening the conversation removes it, also on the other own devices
// through §14.7 Type 5, which then goes also when only reactions were unseen
// (K-5). A reaction counts as no unread item and moves no badge.
//
// Neither the emoji nor any text of a message is logged (§22.8, `c65175ae2`).

part of 'cleona_service.dart';

extension CleonaServiceReactionNotify on CleonaService {
  /// The lines of [conversationId]'s reaction notification, oldest first.
  List<ReactionNotificationLine> reactionNotificationLines(
          String conversationId) =>
      List.unmodifiable(
          _reactionLines[conversationId]?.values ?? const <ReactionNotificationLine>[]);

  /// Called by `_handleReaction` after [personHex]'s reaction [emoji] on
  /// [msg] in [conversationId] was stored ([remove]: taken back).
  void _reactionNotify(String conversationId, UiMessage msg, String personHex,
      String emoji, bool remove) {
    final key = ReactionNotificationLine.keyOf(msg.id, personHex);
    final holds = msg.reactions.values.any((s) => s.contains(personHex));
    if (!holds) {
      _reactionLineDrop(conversationId, key);
      return;
    }
    // A removal of an emoji the person no longer held: its line stays.
    if (remove) return;
    if (!msg.isOutgoing || personHex == identity.userIdHex) return;
    if (SystemChannels.isSystemChannel(conversationId)) return;
    // K-1: the owner counts the reactions of this group (§16.2.5).
    if (_groupReactsViaOwner(conversationId)) return;
    if (!notificationSound.settings.reactionNotify) return;
    if (_reactionSuppressed(conversationId)) return;

    final conv = conversations[conversationId];
    final last = _lastNotifiedAt[conversationId];
    final now = DateTime.now();
    // L4: within the 2 s the line is added silently (E-1).
    final alert = last == null ||
        now.difference(last).inMilliseconds >=
            CleonaService._notificationDebounceMs;
    if (alert) {
      _signalNotification(soundName: conv?.notificationSoundName);
      _lastNotifiedAt[conversationId] = now;
    }
    // L5: in the foreground the app rang; no system notification.
    if (_isAppResumed) return;

    final name = _contacts[personHex]?.displayName ??
        (personHex.length > 8 ? personHex.substring(0, 8) : personHex);
    final shown = notificationShown(
        kind: NotificationKind.reaction,
        title: name,
        body: reactionNotificationText(emoji, msg, notificationWord),
        withoutContent: notificationWithoutContent,
        words: notificationWord);
    final lines = _reactionLines.putIfAbsent(
        conversationId, () => LinkedHashMap<String, ReactionNotificationLine>());
    // A replaced reaction moves to the end: it is the newest.
    lines.remove(key);
    lines[key] = ReactionNotificationLine(key, shown.title, shown.body);
    _reactionPublish(ReactionNotificationUpdate(
      conversationId: conversationId,
      lines: List.unmodifiable(lines.values),
      added: key,
      alert: alert,
      bySystem: alert && notificationSoundBySystem,
    ));
  }

  /// Quiet hours, master mute, L1, L2 and L3 for a reaction — as
  /// `_shouldSuppressNotification` for a message, except that the first
  /// collection does not count it for its batch (E-5, D-124).
  bool _reactionSuppressed(String conversationId) {
    if (notificationSilenced(
        masterMute: masterMute,
        settings: notificationSound.settings,
        now: DateTime.now())) {
      return true;
    }
    if (_isAppResumed && _activeConversationId == conversationId) return true;
    final conv = conversations[conversationId];
    if (conv != null) {
      final enabled = conv.notificationsEnabled ??
          notificationSound.settings
              .defaultForType(isGroup: conv.isGroup, isChannel: conv.isChannel);
      if (!enabled) return true;
    }
    return _inFirstCollection;
  }

  /// E-3: the line [key] leaves the reaction notification of
  /// [conversationId], silently; with none left the notification goes.
  void _reactionLineDrop(String conversationId, String key) {
    final lines = _reactionLines[conversationId];
    if (lines == null || lines.remove(key) == null) return;
    if (lines.isEmpty) _reactionLines.remove(conversationId);
    _reactionPublish(ReactionNotificationUpdate(
      conversationId: conversationId,
      lines: List.unmodifiable(lines.values),
      removed: key,
    ));
  }

  /// The conversation was opened here or on another own device (§14.7
  /// Type 5): its reaction notification goes. Returns whether reactions
  /// were not yet seen. The first opening after a start removes it in any
  /// case — the list starts empty, a notification may still stand.
  bool _reactionNotificationsClear(String conversationId) {
    final had = _reactionLines.remove(conversationId)?.isNotEmpty ?? false;
    if (had || _reactionClearedSinceStart.add(conversationId)) {
      _reactionPublish(ReactionNotificationUpdate(
        conversationId: conversationId,
        lines: const [],
        cleared: true,
      ));
    }
    return had;
  }

  /// §14.7 Type 5: the conversation was read on this device — the other own
  /// devices mark it and remove its notifications (K-5).
  void _twinReadMarkSend(String conversationId) {
    twinReadMarksSent++;
    _sendTwinSync(
        proto.TwinSyncType.TWIN_READ_RECEIPT,
        Uint8List.fromList(
            utf8.encode(jsonEncode({'conversationId': conversationId}))));
  }

  /// Hands [update] to the platform. Never throws; logs counts only.
  void _reactionPublish(ReactionNotificationUpdate update) {
    final id = update.conversationId;
    _log.info('reaction notification '
        '${id.length > 8 ? id.substring(0, 8) : id}: '
        '${update.lines.length} line(s)'
        '${update.added != null ? (update.alert ? ', added' : ', added silently') : ''}'
        '${update.removed != null ? ', one removed' : ''}'
        '${update.cleared ? ', removed on reading' : ''}');
    try {
      onReactionNotification?.call(update);
    } catch (e) {
      // The type only: the platform's error may quote the text.
      _log.warn('reaction notification failed: ${e.runtimeType}');
    }
  }
}
