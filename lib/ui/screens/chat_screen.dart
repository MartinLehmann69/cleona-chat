import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:image_picker/image_picker.dart';
import 'package:video_player/video_player.dart';
import 'package:just_audio/just_audio.dart';
import 'package:record/record.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:share_plus/share_plus.dart';
import 'package:emoji_picker_flutter/emoji_picker_flutter.dart';
import 'package:cleona/main.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/service/notification_sound_service.dart';
import 'package:cleona/core/ipc/ipc_client.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/ui/screens/call_screen.dart';
import 'package:cleona/ui/screens/group_call_screen.dart';
import 'package:cleona/ui/screens/group_profile_screen.dart';
import 'package:cleona/ui/components/profile_avatar.dart';
import 'package:cleona/ui/components/reconcile_widgets.dart';
import 'package:cleona/ui/theme/skin.dart';
import 'package:cleona/ui/theme/skins.dart';
import 'package:cleona/ui/theme/character_profile.dart';
import 'package:cleona/ui/theme/theme_access.dart';
import 'package:cleona/ui/components/group_alone_dialog.dart';
import 'package:cleona/ui/components/channel_collect_notice.dart';
import 'package:cleona/ui/components/leaves_protection_notice.dart';
import 'package:cleona/ui/components/forward_picker.dart';
import 'package:cleona/ui/components/media_consent_dialog.dart';
import 'package:cleona/ui/components/pick_media.dart';
import 'package:cleona/ui/components/message_bubble.dart';
import 'package:cleona/ui/components/message_boundary_nav.dart';
import 'package:cleona/ui/components/app_bar_scaffold.dart';
import 'package:cleona/ui/components/contact_name.dart';
import 'package:cleona/ui/components/system_notice_text.dart';
import 'package:cleona/core/identity/identity_manager.dart';
import 'package:cleona/core/media/clipboard_helper.dart';
import 'package:cleona/core/media/media_store.dart';
import 'package:cleona/core/media/media_vault.dart';
import 'package:cleona/core/media/transient_files.dart';
import 'package:cleona/ui/components/app_screenshot_button.dart';
import 'package:cleona/core/media/link_preview_fetcher.dart';
import 'package:cleona/core/archive/archive_placeholder.dart';
import 'package:cleona/ui/components/archive_placeholder_tile.dart';
import 'package:cleona/ui/components/archive_retrieval_state.dart';
import 'package:cleona/ui/components/message_translation.dart';
import 'package:cleona/core/translation/model_catalog.dart'
    show catalogLanguageForAppLocale;
import 'package:cleona/ui/components/archive_preview_cache.dart';
import 'package:cleona/ui/components/auto_download_rows.dart';
import 'package:cleona/ui/components/media_missing_tile.dart';
import 'package:cleona/ui/components/transfer_progress_state.dart';
import 'package:cleona/ui/components/poll_card.dart';
import 'package:cleona/ui/components/report_evidence_picker.dart';
import 'package:cleona/ui/components/moderation_notices.dart';
import 'package:cleona/ui/components/moderation_requests.dart'
    show
        ChannelModerationView,
        CsamAdminView,
        CsamAppealPanel,
        ObjectionPanel,
        OwnReportLines;
import 'package:cleona/ui/components/post_report_panel.dart'
    show OpenPostReport, PostReportPanel, openPostReportsOf;
import 'package:cleona/core/moderation/moderation_config.dart' show ReportCategory;
import 'package:cleona/core/service/channel_moderation_service.dart'
    show channelReportEvidenceValid, channelReportNeedsEvidence, kChannelReportMaxEvidence;
import 'package:cleona/ui/components/calendar_event_card.dart';
import 'package:cleona/ui/screens/poll_editor_screen.dart';
import 'package:cleona/core/channels/system_channels.dart' as sys_ch;
import 'package:cleona/ui/date_format.dart' as df;
import 'package:cleona/core/contact/channel_uri.dart';
import 'package:mycelium/durable_id.dart' show kChannelModeration;

/// Defensive base64 decode for image fields persisted in conversations.
/// Wraps base64Decode's FormatException — invalid input returns null and the
/// caller can fall back to a placeholder. Image-codec errors (valid base64,
/// invalid image bytes) are still caught by Image.memory's errorBuilder. #R2.
Uint8List? _safeBase64Decode(String? input) {
  if (input == null || input.isEmpty) return null;
  try {
    return base64Decode(input);
  } catch (_) {
    return null;
  }
}

/// Escape closes what [child] shows (owner 13.10.2026): the emoji choice of
/// the input field and the reaction sheet, as dialogs on the desktop do. The
/// focus node takes the focus when the picker appears, so Escape reaches it
/// although the input field gave the focus up.
class _EscapeCloses extends StatelessWidget {
  final VoidCallback onEscape;
  final Widget child;
  const _EscapeCloses({required this.onEscape, required this.child});

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): onEscape,
        },
        child: Focus(autofocus: true, child: child),
      );
}

/// The emoji choice under the input field; [onClose] on Escape.
Widget inputEmojiPanel({
  required Config config,
  required void Function(String emoji) onEmoji,
  required VoidCallback onClose,
}) =>
    _EscapeCloses(
      onEscape: onClose,
      child: SizedBox(
        height: 260,
        child: EmojiPicker(
          key: const ValueKey('input_emoji_picker'),
          onEmojiSelected: (category, emoji) => onEmoji(emoji.emoji),
          config: config,
        ),
      ),
    );

/// The reaction sheet: quick row and full picker. A choice or Escape closes
/// the sheet ([sheetContext] is the sheet's own route).
Widget reactionSheet({
  required BuildContext sheetContext,
  required List<String> quickEmojis,
  required bool Function(String emoji) isOwn,
  required void Function(String emoji) onReact,
  required Config config,
}) {
  final colorScheme = Theme.of(sheetContext).colorScheme;
  void react(String emoji) {
    Navigator.of(sheetContext).pop();
    onReact(emoji);
  }

  return _EscapeCloses(
    onEscape: () => Navigator.of(sheetContext).pop(),
    child: SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 8),
          Container(
            width: 40, height: 4,
            decoration: BoxDecoration(
              color: colorScheme.onSurfaceVariant.withAlpha(80),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          // Quick-reaction row
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
              children: quickEmojis.map((emoji) {
                final selected = isOwn(emoji);
                return InkWell(
                  borderRadius: BorderRadius.circular(20),
                  onTap: () => react(emoji),
                  child: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: selected ? BoxDecoration(
                      color: colorScheme.primaryContainer,
                      shape: BoxShape.circle,
                    ) : null,
                    child: Text(emoji, style: const TextStyle(fontSize: 24)),
                  ),
                );
              }).toList(),
            ),
          ),
          Divider(height: 1, color: colorScheme.outlineVariant),
          // Full emoji picker
          SizedBox(
            height: 300,
            child: EmojiPicker(
              key: const ValueKey('reaction_picker'),
              onEmojiSelected: (category, emoji) => react(emoji.emoji),
              config: config,
            ),
          ),
        ],
      ),
    ),
  );
}

/// The action a tap on a reaction chip reports, followed by the emoji.
const String kReactionChipAction = 'reaction:';

class ChatScreen extends StatefulWidget {
  final String conversationId;
  final String displayName;
  final bool isGroup;
  final bool isChannel;

  const ChatScreen({
    super.key,
    required this.conversationId,
    required this.displayName,
    this.isGroup = false,
    this.isChannel = false,
  });

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _textController = TextEditingController();
  final _scrollController = ScrollController();
  final _inputFocusNode = FocusNode();
  // Stable key for the message TextField — prevents Flutter from disposing
  // the EditableTextState (and its platform text-input connection) when the
  // Column child-count shifts due to conditional banners appearing/disappearing.
  final _textFieldKey = GlobalKey();

  // Focus-guard: tracks whether the input was focused before a build() so we
  // can restore it in a post-frame callback if incoming events (delivery
  // receipts, typing indicators, state changes) trigger a rebuild that
  // transiently drops the platform text-input connection on Linux/GTK.
  bool _inputHadFocusBeforeBuild = false;

  // Edit mode state
  String? _editingMessageId;

  /// The text the message had when the edit began. An edit that leaves it
  /// unchanged is not sent (rule 5: no traffic without a purpose).
  String? _editingOriginalText;

  /// §16.2.2: the question "delete the group?" is on screen — it is shown
  /// once per opening, never stacked by the rebuilds a state change brings.
  bool _aloneQuestionShowing = false;

  /// §16.2.2: "When every other member has left or been removed and the own
  /// identity is the only member, the application asks once whether to
  /// delete the group." Asked when the group is opened, or at once while it
  /// is open: the question concerns this conversation, so it comes where
  /// the user is looking at it, not over another screen. The flag lives in
  /// the service ([GroupInfo.aloneQuestion]); on the desktop it reaches this
  /// window with the state over IPC, on Android/iOS the service is in-process.
  Future<void> _askAlone(ICleonaService service) async {
    final group = service.groups[widget.conversationId];
    if (!mounted || group == null || !group.aloneQuestionDue) {
      _aloneQuestionShowing = false;
      return;
    }
    final delete = await showGroupAloneDialog(context, groupName: group.name);
    // Closed without an answer: the question stays due for the next opening.
    if (delete == null) return;
    final ok = await service.answerGroupAloneQuestion(widget.conversationId,
        delete: delete);
    if (delete && ok && mounted) Navigator.pop(context);
  }

  bool _isGroupManager(ICleonaService? service) {
    if (service == null || !widget.isGroup) return false;
    final group = service.groups[widget.conversationId];
    if (group == null) return false;
    final role = group.members[service.nodeIdHex]?.role;
    return role == 'owner' || role == 'admin';
  }

  /// §15.7: the counterpart of this DM deleted their own identity. Groups
  /// and channels can never trigger this — the IDENTITY_DELETED handler in
  /// cleona_service.dart drops a departed member from `group.members` /
  /// `channel.members` instead of touching a `ContactInfo.status`, so this
  /// predicate is DM-only by construction, not by an extra check here.
  ///
  /// Single choke point for the read-only gate: every write path into this
  /// conversation (send, edit, delete, react, reply, resend, paste, drag &
  /// drop, voice message, call) asks this before doing anything — reading
  /// and exporting (copy, save, share, forward-out) are exempt on purpose,
  /// §15.7 keeps those ("archives the conversation read-only" — not
  /// "inaccessible"). `ContactInfo.isDeleted` carries the actual predicate;
  /// this wrapper only adds the DM/group/channel routing.
  bool _isDeletedContactChat(ICleonaService? service) {
    if (widget.isGroup || widget.isChannel) return false;
    return service?.getContact(widget.conversationId)?.isDeleted ?? false;
  }

  /// §16.2.2 (S403, owner decision 03.10.2026, V2 = B): this device was
  /// removed from this group (or left channel) by an owner or an admin.
  /// The conversation STAYS readable, marked as removed — writing is
  /// blocked at the service (it no longer holds the group, every send
  /// path asks first) and here in the UI, like `_isDeletedContactChat`
  /// above: send, edit, delete, react, reply, poll, call — reading and
  /// exporting stay.
  bool _isRemovedFromGroup(ICleonaService? service) =>
      (widget.isGroup || widget.isChannel) &&
      (service?.isRemovedFromGroup(widget.conversationId) ?? false);

  /// §16.3: a public channel (system channels included, §16.7) offers no
  /// polls and no reactions — its readers read and do not write (S459 KS-3).
  bool _isPublicChannel(ICleonaService? service) =>
      widget.isChannel &&
      (service?.channels[widget.conversationId]?.isPublic ?? false);


  // Search state
  bool _isSearching = false;
  final _searchTextController = TextEditingController();
  String _chatSearchQuery = '';
  List<int> _searchMatchIndices = [];
  int _currentSearchIndex = -1;

  // Typing indicator: debounce sending
  DateTime? _lastTypingSent;
  /// The text [_onTextChanged] last saw — a value change with the same text
  /// is a selection or composing change, not typing.
  String _lastTypedText = '';
  ICleonaService? _cachedService;

  // EmojiPicker Config cache — keyed on PLATFORM brightness (instant, single
  // flip per OS event) instead of ColorScheme.brightness (which hard-flips at
  // t=0.5 inside the 400ms AnimatedTheme transition, triggering a second
  // _updateEmojis() call in the package that races on the shared mutable
  // _categoryEmoji list → TabBar length mismatch → crash).
  Brightness? _emojiCfgBrightness;
  Config? _emojiCfgInput;
  Config? _emojiCfgReaction;

  Config _emojiConfig(ColorScheme cs, double height) {
    final platformBrightness = MediaQuery.platformBrightnessOf(context);
    if (platformBrightness != _emojiCfgBrightness) {
      _emojiCfgBrightness = platformBrightness;
      _emojiCfgInput = null;
      _emojiCfgReaction = null;
    }
    final cached = height > 260 ? _emojiCfgReaction : _emojiCfgInput;
    if (cached != null) return cached;
    final cfg = Config(
      height: height,
      emojiViewConfig: EmojiViewConfig(
        columns: 8,
        emojiSizeMax: 28.0 * (Platform.isAndroid ? 1.2 : 1.0),
        backgroundColor: cs.surface,
      ),
      searchViewConfig: SearchViewConfig(
        backgroundColor: cs.surface,
        buttonIconColor: cs.primary,
      ),
      categoryViewConfig: CategoryViewConfig(
        backgroundColor: cs.surface,
        iconColorSelected: cs.primary,
        indicatorColor: cs.primary,
        iconColor: cs.onSurfaceVariant,
      ),
      bottomActionBarConfig: const BottomActionBarConfig(enabled: false),
    );
    if (height > 260) {
      _emojiCfgReaction = cfg;
    } else {
      _emojiCfgInput = cfg;
    }
    return cfg;
  }

  // Voice recording state
  bool _isRecording = false;
  DateTime? _recordingStartedAt;
  Timer? _recordingTimer;
  Duration _recordingDuration = Duration.zero;
  final AudioRecorder _recorder = AudioRecorder();

  /// The file of the recording in progress — the spoken message in
  /// plaintext (`TransientFiles`). Set by [_startRecording]; whoever ends
  /// the recording takes it with [_takeRecordingPath] and is then
  /// responsible for the file: [_sendMedium] discards it after the
  /// hand-over, the other exits discard it directly.
  String? _recordingPath;

  // Drag & Drop state
  bool _isDragging = false;

  // Reply state
  UiMessage? _replyingToMessage;

  // Tracks the text-empty state to avoid rebuilding on every keystroke —
  // only the empty↔non-empty transition needs a rebuild (mic/send toggle).
  bool _wasTextEmpty = true;

  // Emoji picker state
  bool _showEmojiPicker = false;

  // Tracks the last rendered message count so build() can detect incoming
  // messages and auto-scroll to the bottom. A value of -1 means "first build
  // not yet run" — distinguishes it from the empty-conversation case where
  // length == 0 and we don't want to trigger scroll.
  int _lastRenderedMessageCount = -1;

  // Scroll navigation overlay state — ValueNotifier so toggling rebuilds only
  // the overlay, not the entire chat screen (message list, input area, etc.).
  final _scrollNavNotifier = ValueNotifier<bool>(false);
  // Up/down step to the next message edge, measured on the built items
  // (docs/UI.md "Chat-Scroll-Navigation").
  final _boundaryNav = MessageBoundaryNav();
  int _messageCountWhenScrolledUp = -1;
  bool _suppressScrollNav = false;
  // Hysteresis of the jump-down button (docs/UI.md "Chat-Scroll-Navigation"):
  // shown from 200 px above the end, hidden below 80 px.
  static const double _jumpDownShowDistance = 200;
  static const double _jumpDownHideDistance = 80;
  // True while the reader stands at the end of the history, i.e. closer to
  // it than the button's hide distance. Updated on every change of the scroll
  // offset (_onScrollChanged). When the content extent grows without an
  // offset change — an image that gets its height after the first layout, a
  // keyboard that shrinks the viewport — a reader who was at the end stays
  // there (_onScrollMetricsChanged). S419-RCA-37W03.md 37W03-A.
  bool _stickToBottom = true;
  double _lastSeenMaxExtent = 0;

  // ── Translation of incoming posts (§21.7a, owner S457 E-17) ──────────
  //
  // Every post shows its original; its menu switches it to the translation
  // into the app language and back — a switch per post, kept in the
  // identity's store beside the message (`message_translations`).

  /// The posts switched to their translation, by message id.
  Map<String, MessageTranslationView> _translations = const {};

  /// The posts whose "translate" is running.
  final Set<String> _translating = {};

  Future<void> _loadTranslations() async {
    final service = _cachedService;
    if (service == null) return;
    final lang = AppLocale.read(context).currentLocale;
    final shown = await service.shownTranslations(widget.conversationId, lang);
    if (!mounted) return;
    setState(() => _translations = shown);
  }

  /// The translation to draw at [m] — only one into the current app
  /// language (the language may have changed since it was made).
  MessageTranslationView? _translationOf(UiMessage m, AppLocale locale) {
    final t = _translations[m.id];
    if (t == null) return null;
    return t.targetLanguage == catalogLanguageForAppLocale(locale.currentLocale)
        ? t
        : null;
  }

  Future<void> _translateMessage(UiMessage msg, ICleonaService service) async {
    if (!_translating.add(msg.id)) return;
    setState(() {});
    final locale = AppLocale.read(context);
    MessageTranslationResult r;
    try {
      r = await service.translateMessage(
          widget.conversationId, msg.id, locale.currentLocale);
    } finally {
      _translating.remove(msg.id);
    }
    if (!mounted) return;
    switch (r.outcome) {
      case TranslationOutcome.translated:
        setState(() => _translations = {
              ..._translations,
              msg.id: MessageTranslationView(
                messageId: msg.id,
                text: r.text ?? '',
                sourceLanguage: r.sourceLanguage ?? '',
                targetLanguage: r.targetLanguage ?? '',
              ),
            });
      case TranslationOutcome.modelMissing:
        setState(() {});
        // Only on the user's click (§21.7a, §23.8); then once more.
        if (await showTranslationModelDialog(context, service, r) && mounted) {
          await _translateMessage(msg, service);
        }
      default:
        setState(() {});
        final text = translationOutcomeText(locale, r);
        if (text != null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(text)));
        }
    }
  }

  void _showOriginal(UiMessage msg, ICleonaService service) {
    setState(() => _translations = {..._translations}..remove(msg.id));
    unawaited(service.setMessageTranslationShown(msg.id, false));
  }

  @override
  void initState() {
    super.initState();
    _textController.addListener(_onTextChanged);
    // Rebuild to toggle mic/send button — but ONLY when the empty↔non-empty
    // state actually flips. Rebuilding on every keystroke creates a storm of
    // full widget-tree rebuilds that, combined with incoming-event rebuilds
    // from context.watch<CleonaAppState>, can disrupt the platform text-input
    // connection on Linux/GTK, causing typed characters or Enter-to-send to
    // be lost.
    _textController.addListener(_onTextEmptyChanged);
    // Handle Enter-to-send and Ctrl+V on the TextField's own focus node.
    // onKeyEvent fires BEFORE TextInput processes the keystroke, so returning
    // KeyEventResult.handled prevents the newline from being inserted.
    _inputFocusNode.onKeyEvent = _handleInputKeyEvent;
    _scrollController.addListener(_onScrollChanged);
    // Defer markRead to after first frame — scroll-to-bottom on first render
    // is driven by build() via _lastRenderedMessageCount, which handles the
    // lazy-layout race ListView.builder introduces for long histories.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _cachedService = context.read<CleonaAppState>().service;
      // S366, stage B: the history lies in the storage, not in the
      // state that the service sends by itself — that carries per
      // conversation only the latest message (the list preview).
      // Here, on opening, it is fetched. Without this call
      // the chat showed exactly one line, without an error message.
      _cachedService?.ensureLoaded(widget.conversationId);
      _cachedService?.markConversationRead(widget.conversationId);
      _cachedService?.setActiveConversationId(widget.conversationId);
      // §21.7a: which posts the user switched to their translation.
      unawaited(_loadTranslations());
      // S390: `checkExpiredMessages` stood here. §9.3 — "There is no timer
      // that expires messages"; opening a conversation otherwise gave a
      // message a final state merely by looking at it.
    });
  }

  /// Key handler for the message input field.
  /// Enter (without Shift) sends the message / saves edit.
  /// Shift+Enter inserts a newline (default TextField behaviour).
  /// Ctrl+V pastes from clipboard.
  KeyEventResult _handleInputKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    if (event.logicalKey == LogicalKeyboardKey.enter &&
        !HardwareKeyboard.instance.isShiftPressed) {
      final service = _cachedService;
      if (service != null) {
        if (_editingMessageId != null) {
          _saveEdit(service);
        } else {
          _send(service);
        }
      }
      return KeyEventResult.handled;
    }

    if (event.logicalKey == LogicalKeyboardKey.keyV &&
        HardwareKeyboard.instance.isControlPressed) {
      final service = _cachedService;
      if (service != null) _pasteFromClipboard(service);
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _cachedService?.setActiveConversationId(null);
    _textController.removeListener(_onTextChanged);
    _textController.removeListener(_onTextEmptyChanged);
    _textController.dispose();
    _searchTextController.dispose();
    _scrollController.removeListener(_onScrollChanged);
    _scrollController.dispose();
    _scrollNavNotifier.dispose();
    _inputFocusNode.dispose();
    // Leaving the chat in the middle of a recording abandons it: the file
    // goes once the recorder has let go of it.
    final abandoned = _takeRecordingPath();
    _recorder.dispose().whenComplete(
        () => TransientFiles.discardSurface(abandoned));
    _recordingTimer?.cancel();
    super.dispose();
  }

  /// Returns the subtitle as a plain [String] for use with [AppBarScaffold].
  String? _buildSubtitleText(BuildContext context, ICleonaService? service) {
    final locale = AppLocale.read(context);
    if (!widget.isGroup && !widget.isChannel && service is IpcClient) {
      if (service.isContactTyping(widget.conversationId)) {
        // Typing indicator — AppBarScaffold shows it as static text.
        // Search mode has no subtitle — the AppBar title is fully consumed by the search TextField.
        return locale.get('typing');
      }
    }
    if (widget.isChannel) {
      final channel = service?.channels[widget.conversationId];
      if (channel != null) {
        if (sys_ch.SystemChannels.isSystemChannel(widget.conversationId)) {
          return locale.get('channel_public');
        }
        return locale.tr('subscribers_count', {'count': '${channel.members.length}'});
      }
    } else if (widget.isGroup) {
      final group = service?.groups[widget.conversationId];
      if (group != null) {
        return locale.tr('members_count', {'count': '${group.members.length}'});
      }
    } else {
      return widget.conversationId.substring(0, 16);
    }
    return null;
  }

  void _updateSearchResults(List<UiMessage> messages) {
    if (_chatSearchQuery.isEmpty) {
      _searchMatchIndices = [];
      _currentSearchIndex = -1;
      return;
    }
    final q = _chatSearchQuery.toLowerCase();
    _searchMatchIndices = [];
    for (var i = 0; i < messages.length; i++) {
      if (messages[i].text.toLowerCase().contains(q)) {
        _searchMatchIndices.add(i);
      }
    }
    if (_searchMatchIndices.isNotEmpty) {
      _currentSearchIndex = _searchMatchIndices.length - 1; // Start at latest match
      _scrollToMessage(_searchMatchIndices[_currentSearchIndex]);
    } else {
      _currentSearchIndex = -1;
    }
  }

  /// Puts the search hit [index] at the top edge of the list (or, near the
  /// end, fully visible), measured on the built items; a hit that is not
  /// built yet is approached in bounded steps.
  void _scrollToMessage(int index) =>
      _boundaryNav.revealIndex(_scrollController, index);

  void _navigateSearchResult(int delta, List<UiMessage> messages) {
    if (_searchMatchIndices.isEmpty) return;
    setState(() {
      _currentSearchIndex = (_currentSearchIndex + delta) % _searchMatchIndices.length;
      if (_currentSearchIndex < 0) _currentSearchIndex = _searchMatchIndices.length - 1;
    });
    _scrollToMessage(_searchMatchIndices[_currentSearchIndex]);
  }

  void _onTextChanged() {
    // The controller notifies on EVERY value change, also when only the
    // selection or the composing range moves (Ctrl+A, cursor keys, a click
    // into the field). Only a changed TEXT is typing (S410 gui-04 4.22:
    // Ctrl+A sent a second indicator whose 5 s window outlasted the
    // cleared field at the receiver, S410-BEFUND8-BAU.md §5).
    final text = _textController.text;
    if (text == _lastTypedText) return;
    _lastTypedText = text;
    if (text.isEmpty) return;
    final now = DateTime.now();
    // Debounce: max once per 3 seconds
    if (_lastTypingSent != null && now.difference(_lastTypingSent!).inSeconds < 3) return;
    _lastTypingSent = now;
    _cachedService?.sendTypingIndicator(widget.conversationId);
  }

  /// Triggers a rebuild only when the text field transitions between empty and
  /// non-empty (or vice versa), so the mic↔send button toggle updates without
  /// causing a full rebuild on every keystroke. Reduces rebuild frequency by
  /// ~10–50x during active typing, which prevents the platform text-input
  /// connection from being disrupted by overlapping rebuild frames on Linux/GTK.
  void _onTextEmptyChanged() {
    final isEmpty = _textController.text.isEmpty;
    if (isEmpty != _wasTextEmpty) {
      _wasTextEmpty = isEmpty;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final appState = context.watch<CleonaAppState>();
    final service = appState.service;
    final conv = service?.conversations[widget.conversationId];
    final List<UiMessage> messages = conv?.messages ?? [];
    if (widget.isGroup &&
        service != null &&
        !_aloneQuestionShowing &&
        (service.groups[widget.conversationId]?.aloneQuestionDue ?? false)) {
      _aloneQuestionShowing = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _askAlone(service));
    }

    // Focus-guard: snapshot whether the input field was focused BEFORE this
    // rebuild. Incoming events (delivery receipts, typing indicators, new
    // messages) trigger notifyListeners → context.watch rebuild. On Linux/GTK
    // this can transiently disrupt the platform TextInputConnection, causing
    // typed characters or Enter-to-send to be lost. The post-frame callback
    // below restores focus if it was stolen by the rebuild.
    _inputHadFocusBeforeBuild = _inputFocusNode.hasFocus;
    if (_inputHadFocusBeforeBuild && !Platform.isIOS && !Platform.isAndroid) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (_inputHadFocusBeforeBuild && !_inputFocusNode.hasFocus) {
          _inputFocusNode.requestFocus();
        }
      });
    }

    // Auto-scroll on new incoming/outgoing messages while the chat is open.
    // Only scroll when the user is already near the bottom, so scrolled-up
    // reading of history isn't disturbed. The very first render (transition
    // from -1) also triggers a scroll so the initial view lands at the newest
    // message (ListView.builder's lazy maxScrollExtent makes the initState()
    // scroll unreliable for long histories).
    if (messages.length != _lastRenderedMessageCount) {
      final previousCount = _lastRenderedMessageCount;
      final isFirstRender = previousCount < 0;
      final grew = messages.length > previousCount;
      _lastRenderedMessageCount = messages.length;
      final lastIsOutgoing = grew && messages.isNotEmpty && messages.last.isOutgoing;
      if ((isFirstRender || grew) && (isFirstRender || lastIsOutgoing || _isNearBottom())) {
        _scrollToBottomAfterBuild();
      } else if (grew) {
        // The reader is away from the end and the new message lands below
        // the viewport. A change of the content extent notifies no scroll
        // listener (Flutter SDK, class documentation of ScrollPosition), so
        // the jump-down overlay is re-evaluated after layout. Its badge
        // counts from what the reader had before this arrival
        // (S412-RCA-LAUF8-A-OBERFLAECHE.md A-1).
        if (_messageCountWhenScrolledUp < 0) {
          _messageCountWhenScrolledUp = previousCount;
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _onScrollChanged();
        });
      }
    }

    // Body content shared between normal and search scaffold variants.
    final chatBodyInner = DropTarget(
      onDragDone: (details) async {
        // §15.7: a dropped file is a send, same as the (already-hidden)
        // attach button — the drop target itself isn't gated by any widget
        // visibility, so it needs its own check. §16.2.2 (S403, V2): a
        // removed member writes nothing either.
        if (_isDeletedContactChat(service) ||
            _isRemovedFromGroup(service) ||
            !_canPostInGroup(service)) {
          return;
        }
        for (final file in details.files) {
          final path = file.path;
          if (service != null) {
            await _sendMedium(service, path);
          }
        }
        _scrollToBottomAfterBuild();
      },
      onDragEntered: (_) => setState(() => _isDragging = true),
      onDragExited: (_) => setState(() => _isDragging = false),
      child: Stack(
        children: [
          Column(
            children: [
              // §14.6.3 (S422), §13.5.2 (S445): the older history and the
              // attachments of this chat held elsewhere, named with size and
              // way — fetched only on the user's button.
              if (service != null) _buildOlderHistoryNotice(context, service),
              // Pending DM config proposal banner (show when PEER proposed, not when WE proposed)
              if (!widget.isGroup && !widget.isChannel && conv?.pendingConfigProposal != null && conv?.pendingConfigProposer == widget.conversationId)
                _buildConfigProposalBanner(context, conv!, service),
              // B-3 (v4_2 §16.2.2): an invited group is joined explicitly.
              if (widget.isGroup &&
                  service?.groups[widget.conversationId]?.joined == false)
                _buildGroupJoinBanner(context, service!),
              // §16.3, §8.1 (S446 K8a): a reader of a public channel whose
              // last collection found no fixed neighbour relay.
              if (widget.isChannel &&
                  (service?.channelCannotCollect(widget.conversationId) ??
                      false))
                const ChannelCannotCollectNotice(),
              Expanded(
                child: GestureDetector(
                  onTap: () => _inputFocusNode.unfocus(),
                  behavior: HitTestBehavior.translucent,
                  child: Stack(
                  children: [
                    _ChatBackground(
                      child: messages.isEmpty
                      ? Center(
                          child: Text(
                            locale.get('no_messages_yet'),
                            style: TextStyle(color: Theme.of(context).colorScheme.outline),
                          ),
                        )
                      // A reader at the end stays there when a bubble grows
                      // after the first layout (_onScrollMetricsChanged).
                      : NotificationListener<ScrollMetricsNotification>(
                        onNotification: _onScrollMetricsChanged,
                        child: ListView.builder(
                          controller: _scrollController,
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          padding: const EdgeInsets.all(8),
                          itemCount: messages.length,
                          itemBuilder: (context, index) {
                            final msg = messages[index];
                            final isHighlighted = _isSearching &&
                                _currentSearchIndex >= 0 &&
                                _currentSearchIndex < _searchMatchIndices.length &&
                                _searchMatchIndices[_currentSearchIndex] == index;
                            final bubble = _MessageBubble(
                              message: msg,
                              isEditing: _editingMessageId == msg.id,
                              isGroup: widget.isGroup || widget.isChannel,
                              senderDisplayName: _getSenderName(msg, service),
                              chatConfig: conv?.config,
                              // §15.7: closes reply/react/edit/delete/resend
                              // in the message-actions menu — copy, save,
                              // share and forward-out stay (read/export).
                              // §16.2.2 (S403, V2): the same for a group
                              // this device was removed from.
                              readOnlyArchive: _isDeletedContactChat(service) ||
                                  _isRemovedFromGroup(service),
                              // §16.3: no reactions in a public channel.
                              reactionsOffered: !_isPublicChannel(service),
                              onMessageAction: (action, m) => _handleMessageAction(action, m, service),
                              ownIdHex: service?.nodeIdHex,
                              translation: _translationOf(msg, locale),
                              isTranslating: _translating.contains(msg.id),
                              isSearchHighlight: isHighlighted,
                              browserOpenMode: service?.linkPreviewSettings.browserOpenMode ?? BrowserOpenMode.normal,
                            );
                            if (df.needsDateSeparator(
                                index > 0 ? messages[index - 1].timestamp : null,
                                msg.timestamp)) {
                              final cs = Theme.of(context).colorScheme;
                              return _boundaryNav.anchor(index: index, child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Center(
                                    child: Container(
                                      margin: const EdgeInsets.symmetric(vertical: 8),
                                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                                      decoration: BoxDecoration(
                                        color: cs.surfaceContainerHighest.withValues(alpha: 0.7),
                                        borderRadius: BorderRadius.circular(12),
                                      ),
                                      child: Text(
                                        df.formatDateSeparator(msg.timestamp, locale),
                                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                          color: cs.onSurfaceVariant,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ),
                                  bubble,
                                ],
                              ));
                            }
                            return _boundaryNav.anchor(index: index, child: bubble);
                          },
                        ),
                      ),
                    ),
                    Positioned(
                      bottom: 8,
                      right: 12,
                      child: ValueListenableBuilder<bool>(
                        valueListenable: _scrollNavNotifier,
                        builder: (context, showNav, _) {
                          final mc = _lastRenderedMessageCount;
                          return IgnorePointer(
                            ignoring: !showNav || mc <= 0,
                            child: AnimatedOpacity(
                              opacity: showNav && mc > 0 ? 1.0 : 0.0,
                              duration: const Duration(milliseconds: 200),
                              child: _buildScrollNavOverlay(context, mc),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
                ),
              ),
              _buildInputArea(context, service),
            ],
          ),
          if (_isDragging)
            Positioned.fill(
              child: Container(
                color: Theme.of(context).colorScheme.primary.withValues(alpha: 0.1),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.file_upload, size: 64, color: Theme.of(context).colorScheme.primary),
                      const SizedBox(height: 8),
                      Text(locale.get('drop_files_here'),
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold,
                          color: Theme.of(context).colorScheme.primary)),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    // NO BAND ABOVE THE CHAT. Until S389 a `SecureModeBanner` stood here,
    // which made the state of the send mode visible. §12.1: "The interface
    // offers no delivery-mode control … No per-chat setting, no explanatory
    // dialog, no switch." A band that DISPLAYS a mode presupposes a
    // mode — there is none (§3.3).
    final chatBody = chatBodyInner;

    // Search mode: keep standard Scaffold+AppBar because the title area becomes
    // a full text-field widget, which AppBarScaffold (String-only title) does not
    // support. Body gets SafeArea(top:false) since the AppBar already covers top.
    if (_isSearching) {
      return Scaffold(
        appBar: AppBar(
          title: Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _searchTextController,
                  autofocus: true,
                  style: TextStyle(color: Theme.of(context).colorScheme.onSurface),
                  decoration: InputDecoration(
                    hintText: locale.get('search_messages'),
                    border: InputBorder.none,
                    isDense: true,
                  ),
                  onChanged: (v) {
                    setState(() => _chatSearchQuery = v.trim());
                    _updateSearchResults(messages);
                  },
                ),
              ),
              if (_searchMatchIndices.isNotEmpty)
                Text(
                  locale.tr('search_result_count', {
                    'current': '${_currentSearchIndex + 1}',
                    'total': '${_searchMatchIndices.length}',
                  }),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              IconButton(
                icon: const Icon(Icons.keyboard_arrow_up, size: 20),
                onPressed: () => _navigateSearchResult(-1, messages),
              ),
              IconButton(
                icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                onPressed: () => _navigateSearchResult(1, messages),
              ),
            ],
          ),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => setState(() {
              _isSearching = false;
              _searchTextController.clear();
              _chatSearchQuery = '';
              _searchMatchIndices = [];
              _currentSearchIndex = -1;
            }),
          ),
          actions: [
            AppScreenshotButton(
                forwardingAllowed: conv?.config.allowForwarding ?? true),
          ],
        ),
        body: SafeArea(
          top: false, // AppBar handles top
          child: chatBody,
        ),
      );
    }

    // Normal mode: AppBarScaffold provides the skin-aware hero header.
    final actions = [
      IconButton(
        icon: const Icon(Icons.search),
        tooltip: locale.get('search_messages'),
        onPressed: () => setState(() => _isSearching = true),
      ),
      if (!widget.isGroup && !widget.isChannel)
        IconButton(
          icon: const Icon(Icons.tune),
          tooltip: locale.get('chat_settings'),
          onPressed: () => _showChatSettings(context, service),
        ),
      // §15.7: a deleted contact's inbox key is nobody's anymore — no
      // ringing, no outgoing offer.
      if (!widget.isGroup && !widget.isChannel && !_isDeletedContactChat(service)) ...[
        IconButton(
          icon: const Icon(Icons.call),
          tooltip: locale.get('call_tooltip'),
          onPressed: () => _startCall(context, appState, video: false),
        ),
        IconButton(
          icon: const Icon(Icons.videocam),
          tooltip: locale.get('video_call_tooltip'),
          onPressed: () => _startCall(context, appState, video: true),
        ),
      ],
      // §16.2.2 (S403, V2): a removed member does not ring the group —
      // the group is no longer held, the call would not reach anyone.
      if (widget.isGroup && !_isRemovedFromGroup(service))
        IconButton(
          icon: const Icon(Icons.call),
          tooltip: locale.get('group_call_tooltip'),
          onPressed: () => _startGroupCall(context, appState),
        ),
      // Bug #U7: AppBarScaffold renders actions in a plain Row without
      // overflow handling. On narrow Android screens (~360dp), 5 IconButtons
      // push rightmost actions (poll, info) off the visible edge, so members
      // could not reach the poll-create entry. Group & channel polls/info
      // now live in a single overflow menu that always fits.
      // §23.10: the screenshot button is in the header itself (AppBarScaffold);
      // the chat settings of a group or channel move into this menu, so the
      // header keeps at most four icons on a narrow screen.
      if (widget.isGroup || widget.isChannel)
        PopupMenuButton<String>(
          icon: const Icon(Icons.more_vert),
          tooltip: locale.get('more_options'),
          onSelected: (v) {
            if (v == 'settings') _showChatSettings(context, service);
            if (v == 'poll') _openPollEditor(context);
            if (v == 'info' && widget.isGroup) _showGroupInfo(context, service);
            if (v == 'info' && widget.isChannel) _showChannelInfo(context, service);
          },
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'settings',
              child: Row(children: [
                const Icon(Icons.tune),
                const SizedBox(width: 12),
                Text(locale.get('chat_settings')),
              ]),
            ),
            // §16.2.2 (S403, V2): a removed member starts no polls.
            // §16.3: a public channel offers none (S459 KS-3).
            if (((widget.isGroup && _canPostInGroup(service)) ||
                    (!widget.isGroup && _canPostInChannel(service))) &&
                !_isRemovedFromGroup(service) &&
                !_isPublicChannel(service))
              PopupMenuItem(
                value: 'poll',
                child: Row(children: [
                  const Icon(Icons.poll),
                  const SizedBox(width: 12),
                  Text(locale.get('poll_create')),
                ]),
              ),
            PopupMenuItem(
              value: 'info',
              child: Row(children: [
                const Icon(Icons.info_outline),
                const SizedBox(width: 12),
                Text(locale.get(widget.isGroup
                    ? (_isGroupManager(service) ? 'group_management' : 'group_info')
                    : 'channel_info')),
              ]),
            ),
          ],
        ),
    ];

    return AppBarScaffold(
      // §15.7: "continues to show name and picture with a '(deleted)'
      // suffix." The picture comes from `conv.profilePictureBase64` /
      // `ProfileAvatar` elsewhere and needs no change — the ContactInfo
      // record (and its picture) is kept on purpose, not touched here.
      title: _isDeletedContactChat(service)
          ? '${shownContactName(widget.displayName, locale)}${locale.get('contact_deleted_suffix')}'
          : shownContactName(widget.displayName, locale),
      subtitle: _buildSubtitleText(context, service),
      leading: const BackButton(),
      actions: actions,
      screenshotForwardingAllowed: conv?.config.allowForwarding ?? true,
      body: chatBody,
    );
  }

  void _handleMessageAction(String action, UiMessage msg, ICleonaService? service) {
    if (service == null) return;
    final locale = AppLocale.read(context);

    // A tap on a reaction chip: the own reaction is taken back, any other
    // becomes the own one and replaces it (one reaction per person).
    if (action.startsWith(kReactionChipAction)) {
      final emoji = action.substring(kReactionChipAction.length);
      final own = msg.reactions[emoji]?.contains(service.nodeIdHex) ?? false;
      service.sendReaction(
        conversationId: widget.conversationId,
        messageId: msg.id,
        emoji: emoji,
        remove: own,
      );
      return;
    }

    switch (action) {
      case 'edit':
        setState(() {
          _editingMessageId = msg.id;
          _editingOriginalText = msg.text;
          _textController.value = TextEditingValue(
            text: msg.text,
            selection: TextSelection.collapsed(offset: msg.text.length),
          );
        });
        // S410 B1-1: the tap on the 3-dot icon took the focus from the field
        // (desktop: a tap outside a text field unfocuses it). Give it back,
        // cursor at the end, so what the user types lands in the field. The
        // field becomes the scope's focused child; when the action sheet
        // closes, the route restores exactly that child.
        _inputFocusNode.requestFocus();
        break;
      case 'delete':
        _confirmDelete(msg, service);
        break;
      case 'download':
        service.acceptMediaDownload(widget.conversationId, msg.id);
        break;
      // §21.6: fetch an offloaded medium back FROM THE SHARE. Not a network
      // send — this never reaches the seam (§22.5) and produces no packet.
      //
      // The holder carries the UI-side latch: a second tap while a run is in
      // flight returns false and sends nothing. The binding latch stays in
      // `ArchiveManager.retrieveToMediaStore`, where `ipc_server.dart` says it
      // belongs; this one only keeps the surface from asking twice.
      case 'archive_retrieve':
        unawaited(ArchiveRetrievalState.instance.request(msg.id));
        break;
      case 'forward':
        _showForwardPicker(msg, service);
        break;
      case 'save_media':
        _saveMediaToDownloads(msg);
        break;
      case 'share_media':
        _shareMedia(msg);
        break;
      case 'copy_media':
        _copyMediaToClipboard(msg);
        break;
      // §21.7a: the switch per post (owner S457 E-17).
      case 'translate':
        unawaited(_translateMessage(msg, service));
        break;
      case 'show_original':
        _showOriginal(msg, service);
        break;
      case 'copy_text':
        Clipboard.setData(ClipboardData(text: msg.text));
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
                content: Text(locale.get('copied_to_clipboard')),
                duration: const Duration(seconds: 1)),
          );
        }
        break;
      case 'reply':
        setState(() {
          _replyingToMessage = msg;
          _editingMessageId = null;
          _editingOriginalText = null;
        });
        break;
      case 'react':
        _showReactionPicker(msg, service);
        break;
      case 'resend':
        // §9.3: the old entry goes, the new attempt gets a new
        // identifier.
        service.resendFailedMessage(widget.conversationId, msg.id);
        break;
    }
  }

  Future<void> _saveMediaToDownloads(UiMessage msg) async {
    // S469 A-2 measurement M-1 (`S469-RCA-ANDROID.md`): one line per way out
    // of this method — message id prefix and byte counts only, never the
    // content, the file name or the folder.
    final log = CLogger.get('save_media', profileDir: AppPaths.dataDir);
    final id = msg.id.length > 8 ? msg.id.substring(0, 8) : msg.id;
    if (msg.filePath == null) {
      log.info('save_media: $id has no file — nothing saved');
      return;
    }
    // §21.4.2 / D-49 (S432): the saved file lies unencrypted on the device —
    // said once per device, before the first save.
    await LeavesProtectionNotice.showOnce(context, LeavesProtectionKind.save);
    if (!mounted) {
      log.info('save_media: $id — the screen was left during the notice, nothing saved');
      return;
    }
    // S362: read decrypted. The TARGET stays plain text — the user
    // has explicitly chosen the folder and wants to open the file there with
    // foreign programs (S362 report section 5).
    final data = MediaStore.instance.readAll(msg.filePath!);
    if (data == null) {
      log.info('save_media: no plaintext for $id (readAll null) — nothing saved, no message shown');
      return;
    }

    // Determine download directory (configurable per-identity, Architecture 15.6.3)
    final customDir = _cachedService?.mediaSettings.downloadDirectory;
    final String downloadDirPath;
    if (customDir != null && customDir.isNotEmpty) {
      downloadDirPath = customDir;
    } else {
      // §21.5.4 default: desktop `~/Downloads` (Windows home from USERPROFILE,
      // not `HOME`), mobile app-internal (S423 B-4 / A-2).
      downloadDirPath = AppPaths.defaultDownloadDir;
    }
    final downloadDir = Directory(downloadDirPath);
    if (!downloadDir.existsSync()) downloadDir.createSync(recursive: true);

    final destPath = '${downloadDir.path}${Platform.pathSeparator}'
        '${msg.filename ?? msg.filePath!.split('/').last}';

    // The self-copy protection that formerly stood here (`resolveSymbolicLinks`
    // on source and target) is moot with S362: the source is
    // no longer a file but a ciphertext under a different name.
    // Source and target can no longer be the same file.
    await File(destPath).writeAsBytes(data, flush: true);
    log.info('save_media: wrote ${data.length} B for $id '
        '(${customDir != null && customDir.isNotEmpty ? 'chosen folder' : 'default folder'})'
        '${mounted ? ' — confirmation shown' : ' — the screen was left, no confirmation'}');

    if (mounted) {
      final locale = AppLocale.read(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(locale.tr('file_saved_to', {'path': destPath}))),
      );
    }
  }

  Future<void> _shareMedia(UiMessage msg) async {
    if (msg.filePath == null) return;
    // §21.4.2 / D-49 (S432): what goes to another application is outside
    // Cleona — said once per device, before the first share.
    await LeavesProtectionNotice.showOnce(context, LeavesProtectionKind.share);
    if (!mounted) return;
    // S362: the system dialog passes a FILE on to a foreign app —
    // it does not take a URL. The plain text is therefore laid down as a
    // file.
    //
    // **This is an explicit export, not a fallback.** The user
    // chose "Share"; the file goes to another program right away
    // anyway. It is NOT deleted immediately: the system dialog is
    // asynchronous, the receiving app often only reads seconds later, and
    // an immediate deletion would break sharing.
    //
    // S401: it lies in the surface's transient directory instead of the
    // system temp directory (readable there by every account of the
    // machine), and the next start of the surface clears it
    // (`TransientFiles.sweepSurfaceAtStart`) — the one edge after which no
    // receiving app can still be reading.
    final data = MediaStore.instance.readAll(msg.filePath!);
    if (data == null) return;
    final tmp = File(TransientFiles.surfacePath(
        (msg.filename ?? msg.filePath!).split('/').last));
    await tmp.writeAsBytes(data, flush: true);
    await Share.shareXFiles([XFile(tmp.path, name: msg.filename)]);
  }

  Future<void> _copyMediaToClipboard(UiMessage msg) async {
    if (msg.filePath == null) return;
    // The menu offers the item only where it has an effect (S436, S414-12
    // 2b); this guard keeps any other caller to the same rule.
    if (!ClipboardHelper.canCopyMedia(msg.mimeType)) return;
    // S362: read decrypted.
    final data = MediaStore.instance.readAll(msg.filePath!);
    if (data == null) return;

    final bool ok;
    if (Platform.isWindows) {
      // The decrypted image goes from memory to the clipboard as a bitmap;
      // no file is written (§21.4.2).
      ok = await ClipboardHelper.copyImageWindows(data, msg.mimeType!);
    } else {
      // Linux (canCopyMedia admits no other platform): xclip/wl-copy.
      final mimeType = msg.mimeType ?? 'image/png';
      // ── THE BYTES GO VIA STDIN, NOT VIA A PATH (S362) ──
      //
      // `xclip -i <path>` would get to see the ciphertext. But both tools
      // read from standard input, and then neither a path
      // nor a URL goes over the argument list — the plain text stays
      // between two processes.
      //
      // Fixed along the way: the previous `wl-copy` call passed **no
      // input at all** (`Process.run` without stdin) and thus always created
      // an EMPTY clipboard on Wayland. Only the
      // failure branch to `xclip` copied something — on a pure
      // Wayland session, where `xclip` is missing, nothing ever arrived.
      // If the tool is missing entirely, `Process.start` throws — then that is a
      // failure of THIS tool and no reason to skip the next one.
      // Before, a shared `try` caught both, and on
      // a Wayland session without `wl-copy` `xclip` never got its turn.
      Future<bool> feed(String prog, List<String> args) async {
        try {
          final proc = await Process.start(prog, args);
          proc.stdin.add(data);
          await proc.stdin.flush();
          await proc.stdin.close();
          unawaited(proc.stdout.drain<void>());
          unawaited(proc.stderr.drain<void>());
          return await proc.exitCode == 0;
        } catch (_) {
          return false;
        }
      }

      ok = await feed('wl-copy', ['--type', mimeType]) ||
          await feed(
              'xclip', ['-selection', 'clipboard', '-t', mimeType, '-i']);
    }
    // No fallback to the file name as text: under that name there is no
    // file, the medium lies encrypted under `<name>.cmenc` (S414-12 2b).
    // And no "copied" when nothing was copied.
    if (!ok) {
      CLogger.get('clipboard', profileDir: AppPaths.dataDir)
          .warn('copy medium to clipboard failed (${msg.mimeType})');
      return;
    }

    if (mounted) {
      final locale = AppLocale.read(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(locale.get('copied_to_clipboard'))),
      );
    }
  }

  void _showForwardPicker(UiMessage msg, ICleonaService service) =>
      showForwardPicker(context, service,
          sourceConversationId: widget.conversationId, msg: msg);

  void _confirmDelete(UiMessage msg, ICleonaService service) {
    final locale = AppLocale.read(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('delete_message_title')),
        // §21.5.2 "Normative for the UI": the dialog names the effect — gone
        // on the devices, the sealed ciphertext expires in the network.
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(locale.get('delete_message_content')),
            const SizedBox(height: 12),
            Text(locale.get('delete_message_effect')),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(locale.get('cancel')),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(ctx);
              // S119: deleteMessage can legitimately return false (e.g.
              // unsupported conversation type) — a silent failure left the
              // message standing with no feedback (Problem 5 UI half).
              final ok = await service.deleteMessage(widget.conversationId, msg.id);
              if (!ok && mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(locale.get('delete_message_failed'))),
                );
              }
            },
            child: Text(locale.get('delete')),
          ),
        ],
      ),
    );
  }

  void _cancelEdit() {
    setState(() {
      _editingMessageId = null;
      _editingOriginalText = null;
      _textController.clear();
    });
  }

  void _cancelReply() {
    setState(() {
      _replyingToMessage = null;
    });
  }

  void _showReactionPicker(UiMessage msg, ICleonaService? service) {
    if (service == null) return;
    // Quick-reactions row (most used) + full picker below
    const quickEmojis = ['👍', '❤️', '😂', '😮', '😢', '🙏', '🔥', '👏', '🎉', '💯'];
    final colorScheme = Theme.of(context).colorScheme;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => reactionSheet(
        sheetContext: ctx,
        quickEmojis: quickEmojis,
        isOwn: (emoji) =>
            msg.reactions[emoji]?.contains(service.nodeIdHex) ?? false,
        onReact: (emoji) {
          final alreadyReacted = msg.reactions[emoji]?.contains(service.nodeIdHex) ?? false;
          service.sendReaction(
            conversationId: widget.conversationId,
            messageId: msg.id,
            emoji: emoji,
            remove: alreadyReacted,
          );
        },
        config: _emojiConfig(colorScheme, 300),
      ),
    );
  }

  /// §16.2.2: in a group in announcement mode only the owner and the
  /// admins post; a member's input field is locked.
  bool _canPostInGroup(ICleonaService? service) {
    if (!widget.isGroup || service == null) return true;
    final conv = service.conversations[widget.conversationId];
    if (conv == null || !conv.config.announcementOnly) return true;
    final myRole =
        service.groups[widget.conversationId]?.members[service.nodeIdHex]?.role;
    return myRole == 'owner' || myRole == 'admin';
  }

  bool _canPostInChannel(ICleonaService? service) {
    if (!widget.isChannel || service == null) return true;
    if (sys_ch.SystemChannels.isSystemChannel(widget.conversationId)) return true;
    final channel = service.channels[widget.conversationId];
    if (channel == null) return false;
    final myRole = channel.members[service.nodeIdHex]?.role ?? 'subscriber';
    return myRole == 'owner' || myRole == 'admin';
  }

  Widget _buildInputArea(BuildContext context, ICleonaService? service) {
    final locale = AppLocale.read(context);

    // §15.7: counterpart deleted their identity — no text field, no send,
    // no attach, no paste, no mic. Neutral outline color, not the error
    // color: this isn't a failure state, the other person made a choice.
    if (_isDeletedContactChat(service)) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
        ),
        child: Row(
          children: [
            Icon(Icons.archive_outlined, size: 18, color: Theme.of(context).colorScheme.outline),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                locale.get('conversation_archived_deleted'),
                style: TextStyle(
                  color: Theme.of(context).colorScheme.outline,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ),
          ],
        ),
      );
    }

    // §16.2.2 (S403, owner decision 03.10.2026, V2 = B): this device was
    // removed from this group. The conversation STAYS — readable, marked
    // as removed — but no text field, no send, no attach, no paste, no
    // mic. Same shape as the deleted-contact banner above.
    if (_isRemovedFromGroup(service)) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
        ),
        child: Row(
          children: [
            Icon(Icons.person_remove_outlined,
                size: 18, color: Theme.of(context).colorScheme.outline),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                locale.get('group_removed_banner'),
                style: TextStyle(
                  color: Theme.of(context).colorScheme.outline,
                  fontStyle: FontStyle.italic,
                ),
              ),
            ),
          ],
        ),
      );
    }

    // The system channels have their own screen (system_channel_screen.dart,
    // §16.7) and never reach this input area.

    // Subscribers can't post in channels; members can't in a group in
    // announcement mode (§16.2.2).
    if ((widget.isChannel && !_canPostInChannel(service)) ||
        !_canPostInGroup(service)) {
      return Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surface,
          border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
        ),
        child: Center(
          child: Text(
            locale.get('only_owner_admin_can_post'),
            style: TextStyle(
              color: Theme.of(context).colorScheme.outline,
              fontStyle: FontStyle.italic,
            ),
          ),
        ),
      );
    }

    final isEditing = _editingMessageId != null;

    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        border: Border(
          top: BorderSide(color: Theme.of(context).dividerColor),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isEditing)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              margin: const EdgeInsets.only(bottom: 4),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primaryContainer.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Icon(Icons.edit, size: 16, color: Theme.of(context).colorScheme.primary),
                  const SizedBox(width: 8),
                  Text(locale.get('editing_message'),
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.primary,
                      fontSize: 12,
                    ),
                  ),
                  const Spacer(),
                  GestureDetector(
                    onTap: _cancelEdit,
                    child: Icon(Icons.close, size: 16, color: Theme.of(context).colorScheme.outline),
                  ),
                ],
              ),
            ),
          if (_replyingToMessage != null && !isEditing)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              margin: const EdgeInsets.only(bottom: 4),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.secondaryContainer.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(8),
                border: Border(left: BorderSide(color: Theme.of(context).colorScheme.secondary, width: 3)),
              ),
              child: Row(
                children: [
                  Icon(Icons.reply, size: 16, color: Theme.of(context).colorScheme.secondary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_replyingToMessage!.senderNodeIdHex.isNotEmpty)
                          Text(
                            _replyingToMessage!.isOutgoing ? locale.get('you') : _getSenderName(_replyingToMessage!, service),
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Theme.of(context).colorScheme.secondary),
                          ),
                        Text(
                          _replyingToMessage!.text.length > 100 ? '${_replyingToMessage!.text.substring(0, 100)}...' : _replyingToMessage!.text,
                          style: TextStyle(fontSize: 11, color: Theme.of(context).colorScheme.outline),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  GestureDetector(
                    onTap: _cancelReply,
                    child: Icon(Icons.close, size: 16, color: Theme.of(context).colorScheme.outline),
                  ),
                ],
              ),
            ),
          if (_isRecording) ...[
            Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red),
                  onPressed: _cancelRecording,
                  tooltip: locale.get('cancel'),
                ),
                const SizedBox(width: 8),
                const Icon(Icons.fiber_manual_record, color: Colors.red, size: 12),
                const SizedBox(width: 8),
                Text(
                  '${_recordingDuration.inMinutes.toString().padLeft(2, '0')}:${(_recordingDuration.inSeconds % 60).toString().padLeft(2, '0')}',
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                ),
                const Spacer(),
                IconButton.filled(
                  onPressed: () => _stopAndSendRecording(service),
                  icon: const Icon(Icons.send),
                ),
              ],
            ),
          ] else ...[
            Row(
              children: [
                if (!isEditing) ...[
                  IconButton(
                    icon: Icon(_showEmojiPicker ? Icons.keyboard : Icons.emoji_emotions_outlined),
                    tooltip: locale.get('emoji_tooltip'),
                    onPressed: () {
                      final willShow = !_showEmojiPicker;
                      setState(() { _showEmojiPicker = willShow; });
                      if (willShow) {
                        _inputFocusNode.unfocus();
                      }
                    },
                  ),
                  IconButton(
                    icon: const Icon(Icons.attach_file),
                    tooltip: locale.get('attach_file'),
                    onPressed: () => _showAttachmentPicker(service),
                  ),
                  IconButton(
                    icon: const Icon(Icons.content_paste),
                    tooltip: locale.get('paste_from_clipboard'),
                    onPressed: () => _pasteFromClipboard(service),
                  ),
                ],
                Expanded(
                  child: TextField(
                    key: _textFieldKey,
                    controller: _textController,
                    focusNode: _inputFocusNode,
                    enableIMEPersonalizedLearning: false,
                    decoration: InputDecoration(
                      hintText: isEditing ? locale.get('message_hint_editing') : locale.get('message_hint'),
                      border: const OutlineInputBorder(),
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    ),
                    maxLines: 4,
                    minLines: 1,
                  ),
                ),
                const SizedBox(width: 8),
                if (_textController.text.isEmpty && !isEditing)
                  IconButton(
                    icon: const Icon(Icons.mic),
                    tooltip: locale.get('voice_message'),
                    onPressed: _startRecording,
                  )
                else
                  IconButton.filled(
                    onPressed: () => isEditing ? _saveEdit(service) : _send(service),
                    icon: Icon(isEditing ? Icons.check : Icons.send),
                  ),
              ],
            ),
          ],
          if (_showEmojiPicker && !isEditing)
            _buildEmojiPickerPanel(),
        ],
      ),
    );
  }

  Widget _buildEmojiPickerPanel() {
    final colorScheme = Theme.of(context).colorScheme;
    return inputEmojiPanel(
      config: _emojiConfig(colorScheme, 260),
      onClose: () => setState(() => _showEmojiPicker = false),
      onEmoji: (emoji) {
        final cursor = _textController.selection.baseOffset;
        final text = _textController.text;
        final newText = cursor >= 0
            ? text.substring(0, cursor) + emoji + text.substring(cursor)
            : text + emoji;
        final newCursor = cursor >= 0
            ? cursor + emoji.length
            : newText.length;
        _textController.value = TextEditingValue(
          text: newText,
          selection: TextSelection.collapsed(offset: newCursor),
        );
      },
    );
  }

  String _getSenderName(UiMessage msg, ICleonaService? service) {
    if (msg.isOutgoing || (!widget.isGroup && !widget.isChannel) || service == null) return '';
    // System messages (invites, role changes, etc.) have no sender
    if (msg.senderNodeIdHex.isEmpty) return '';
    if (widget.isChannel) {
      final channel = service.channels[widget.conversationId];
      if (channel != null) {
        final member = channel.members[msg.senderNodeIdHex];
        if (member != null) return member.displayName;
      }
    } else {
      final group = service.groups[widget.conversationId];
      if (group != null) {
        final member = group.members[msg.senderNodeIdHex];
        if (member != null) return member.displayName;
      }
    }
    final contact = service.getContact(msg.senderNodeIdHex);
    if (contact != null) {
      // §15.7: a departed group/channel member is dropped from `members`
      // on IDENTITY_DELETED (cleona_service.dart), so this falls through
      // to the kept `ContactInfo` for anyone who was ALSO a direct contact
      // — their old messages in this group still need a name, with the
      // same suffix as everywhere else.
      return contact.isDeleted
          ? '${contact.displayName}${AppLocale.read(context).get('contact_deleted_suffix')}'
          : contact.displayName;
    }
    return msg.senderNodeIdHex.substring(0, 8);
  }

  void _openPollEditor(BuildContext context) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => PollEditorScreen(
        conversationId: widget.conversationId,
        isGroup: widget.isGroup,
        isChannel: widget.isChannel,
      ),
    ));
  }

  void _showGroupInfo(BuildContext context, ICleonaService? service) {
    final locale = AppLocale.read(context);
    if (service == null) return;
    final group = service.groups[widget.conversationId];
    if (group == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(locale.get('group_unavailable'))),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final currentGroup = service.groups[widget.conversationId];
          if (currentGroup == null) return const SizedBox();
          final myRole = currentGroup.members[service.nodeIdHex]?.role ?? 'member';
          final canManage = myRole == 'owner' || myRole == 'admin';
          final isOwner = myRole == 'owner';

          return AlertDialog(
            title: Row(children: [
              ProfileAvatar(
                base64: currentGroup.pictureBase64,
                radius: 18,
                fallback: const Icon(Icons.group),
              ),
              const SizedBox(width: 8),
              Expanded(child: Text(currentGroup.name)),
              // §16.2.2: name, description and image — owner or admin.
              if (canManage)
                IconButton(
                  icon: const Icon(Icons.edit),
                  tooltip: locale.get('group_profile_edit'),
                  onPressed: () =>
                      _openGroupProfile(context, service, setDialogState),
                ),
            ]),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (currentGroup.description?.isNotEmpty ?? false) ...[
                    Text(currentGroup.description!,
                        style: Theme.of(context).textTheme.bodySmall),
                    const SizedBox(height: 8),
                  ],
                  Text(locale.tr('members_count', {'count': '${currentGroup.members.length}'}),
                      style: Theme.of(context).textTheme.titleSmall),
                  const SizedBox(height: 8),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: currentGroup.members.values.map((m) {
                        final isSelf = m.nodeIdHex == service.nodeIdHex;
                        return ListTile(
                          dense: true,
                          leading: Icon(
                            m.role == 'owner' ? Icons.star : m.role == 'admin' ? Icons.shield : Icons.person,
                            size: 20,
                            color: m.role == 'owner' ? Colors.amber : m.role == 'admin' ? Theme.of(context).colorScheme.primary : null,
                          ),
                          title: Text('${m.displayName}${isSelf ? " (${locale.get('you')})" : ""}'),
                          subtitle: Text(
                            m.role == 'owner' ? locale.get('role_owner') : m.role == 'admin' ? locale.get('role_admin') : locale.get('role_member'),
                            style: TextStyle(fontSize: 11, color: m.role == 'owner' ? Colors.amber.shade700 : null),
                          ),
                          trailing: !isSelf && canManage
                              ? PopupMenuButton<String>(
                                  iconSize: 18,
                                  padding: EdgeInsets.zero,
                                  onSelected: (action) async {
                                    if (action == 'remove') {
                                      await service.removeMemberFromGroup(widget.conversationId, m.nodeIdHex);
                                      setDialogState(() {});
                                    } else if (action.startsWith('role_')) {
                                      final newRole = action.substring(5);
                                      await service.setMemberRole(widget.conversationId, m.nodeIdHex, newRole);
                                      setDialogState(() {});
                                    }
                                  },
                                  itemBuilder: (_) => [
                                    if (isOwner && m.role != 'admin')
                                      PopupMenuItem(value: 'role_admin', child: Row(children: [
                                        const Icon(Icons.shield, size: 18), const SizedBox(width: 8), Text(locale.get('make_admin')),
                                      ])),
                                    if (isOwner && m.role != 'member')
                                      PopupMenuItem(value: 'role_member', child: Row(children: [
                                        const Icon(Icons.person, size: 18), const SizedBox(width: 8), Text(locale.get('make_member')),
                                      ])),
                                    if (isOwner)
                                      PopupMenuItem(value: 'role_owner', child: Row(children: [
                                        const Icon(Icons.star, size: 18, color: Colors.amber), const SizedBox(width: 8), Text(locale.get('transfer_ownership')),
                                      ])),
                                    if (canManage)
                                      PopupMenuItem(value: 'remove', child: Row(children: [
                                        const Icon(Icons.person_remove, size: 18, color: Colors.red),
                                        const SizedBox(width: 8),
                                        Text(locale.get('remove'), style: const TextStyle(color: Colors.red)),
                                      ])),
                                  ],
                                )
                              : null,
                        );
                      }).toList(),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              if (canManage)
                TextButton.icon(
                  icon: const Icon(Icons.person_add, size: 18),
                  label: Text(locale.get('invite')),
                  onPressed: () {
                    final candidates = service.acceptedContacts
                        .where((c) => !currentGroup.members.containsKey(c.nodeIdHex))
                        .toList();
                    if (candidates.isEmpty) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(locale.get('all_contacts_in_group'))),
                      );
                      return;
                    }
                    showDialog(
                      context: context,
                      builder: (dlg) => AlertDialog(
                        title: Text(locale.get('invite_member')),
                        content: SizedBox(
                          width: 280,
                          child: ListView(
                            shrinkWrap: true,
                            children: candidates.map((c) => ListTile(
                              leading: const Icon(Icons.person),
                              title: Text(shownContactName(c.displayName, locale)),
                              onTap: () async {
                                Navigator.pop(dlg);
                                await service.inviteToGroup(widget.conversationId, c.nodeIdHex);
                                setDialogState(() {});
                              },
                            )).toList(),
                          ),
                        ),
                        actions: [TextButton(onPressed: () => Navigator.pop(dlg), child: Text(locale.get('cancel')))],
                      ),
                    );
                  },
                ),
              // Every change in this dialog takes effect at once; this
              // button discards nothing, so it reads "close" (S420).
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(locale.get('close')),
              ),
              TextButton.icon(
                icon: Icon(Icons.exit_to_app, size: 18, color: Theme.of(context).colorScheme.error),
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                label: Text(locale.get('leave_group')),
                onPressed: () {
                  // Follow-up fix #U14: owner-aware confirm body — warns the owner
                  // that the ownership is transferred automatically, and
                  // names the transfer target (same logic as in
                  // CleonaService.leaveGroup: first admin, otherwise first
                  // remaining member).
                  final bool iAmOwner = currentGroup.ownerNodeIdHex == service.nodeIdHex;
                  final Iterable<GroupMemberInfo> others = currentGroup.members.values
                      .where((m) => m.nodeIdHex != service.nodeIdHex);
                  String? ownerWarning;
                  if (iAmOwner) {
                    if (others.isEmpty) {
                      ownerWarning = locale.get('leave_last_member_warning');
                    } else {
                      final GroupMemberInfo target =
                          others.where((m) => m.role == 'admin').firstOrNull ?? others.first;
                      ownerWarning = locale.tr('leave_owner_warning', {'name': target.displayName});
                    }
                  }
                  showDialog(
                    context: ctx,
                    builder: (confirmCtx) => AlertDialog(
                      title: Text(locale.get('leave_group_title')),
                      content: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(locale.tr('leave_confirm', {'name': currentGroup.name})),
                          if (ownerWarning != null) ...[
                            const SizedBox(height: 12),
                            Text(
                              ownerWarning,
                              style: TextStyle(color: Theme.of(context).colorScheme.error),
                            ),
                          ],
                        ],
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(confirmCtx),
                          child: Text(locale.get('cancel')),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                          onPressed: () {
                            Navigator.pop(confirmCtx);
                            Navigator.pop(ctx);
                            service.leaveGroup(widget.conversationId, via: 'group_info_dialog');
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (context.mounted) Navigator.pop(context);
                            });
                          },
                          child: Text(locale.get('leave_group')),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          );
        },
      ),
    );
  }

  /// Opens the screen for name, description and image of this group or
  /// channel; the details dialog shows the change when it comes back.
  Future<void> _openGroupProfile(BuildContext context, ICleonaService service,
      StateSetter setDialogState) async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => GroupProfileScreen(
          service: service, conversationId: widget.conversationId),
    ));
    setDialogState(() {});
  }

  void _showChannelInfo(BuildContext context, ICleonaService? service) {
    final locale = AppLocale.read(context);
    if (service == null) return;
    final channel = service.channels[widget.conversationId];
    if (channel == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(locale.get('channel_unavailable'))),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final currentChannel = service.channels[widget.conversationId];
          if (currentChannel == null) return const SizedBox();
          final isSysChannel = sys_ch.SystemChannels.isSystemChannel(widget.conversationId);
          final myRole = currentChannel.members[service.nodeIdHex]?.role ?? 'subscriber';
          final canManage = myRole == 'owner' || myRole == 'admin';
          final isOwner = myRole == 'owner';
          // One answer per build: the rating chip and the notices read it.
          final Future<Map<String, dynamic>>? infoFuture =
              currentChannel.isPublic && !isSysChannel
                  ? service.getChannelModerationInfo(widget.conversationId)
                  : null;

          return AlertDialog(
            title: Row(children: [
              ProfileAvatar(
                base64: currentChannel.pictureBase64,
                radius: 18,
                fallback: const Icon(Icons.campaign),
              ),
              const SizedBox(width: 8),
              Expanded(child: Text(currentChannel.name)),
              // §16.2.2: a private channel — owner or admin.
              if (canManage && !isSysChannel && !currentChannel.isPublic)
                IconButton(
                  icon: const Icon(Icons.edit),
                  tooltip: locale.get('group_profile_edit'),
                  onPressed: () =>
                      _openGroupProfile(context, service, setDialogState),
                ),
            ]),
            content: SizedBox(
              width: 320,
              // Scrolls where the notices and the members do not fit a small
              // screen; where they fit, nothing moves.
              child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Content rating & channel info
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      FutureBuilder<Map<String, dynamic>>(
                        future: infoFuture,
                        builder: (_, snap) {
                          // §16.4: a verdict may have reclassified the
                          // channel; until the answer is there the stored
                          // rating stands.
                          final adult = currentChannel.isAdult ||
                              snap.data?['isAdultContent'] == true;
                          return Chip(
                            avatar: Icon(
                              adult ? Icons.eighteen_up_rating : Icons.check_circle,
                              size: 16,
                              color: adult ? Colors.red : Colors.green,
                            ),
                            label: Text(locale.get(adult
                                ? 'channel_rating_badge_nsfw'
                                : 'channel_rating_badge_sfw')),
                            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            visualDensity: VisualDensity.compact,
                          );
                        },
                      ),
                      if (currentChannel.isPublic)
                        Chip(
                          avatar: const Icon(Icons.public, size: 16),
                          label: Text(locale.get('channel_public')),
                          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          visualDensity: VisualDensity.compact,
                        ),
                      Chip(
                        avatar: const Icon(Icons.language, size: 16),
                        label: Text(currentChannel.language.toUpperCase()),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  // Tombstone and bad badge (§16.4; B13 `moderation_notices.dart`)
                  // follow from the verdicts alone and stand in the answer,
                  // never in the stored channel (S472 H2).
                  // §16.6: the operator is informed of a CSAM hiding (without
                  // the category) and may appeal (B9 state, B13 panel).
                  // §16.4 "The objection": owner and admins object to a first
                  // tombstone verdict within its period; "Feedback to the
                  // reporter": every reporter sees the state of its own
                  // reports (S444 K5 info, K7).
                  if (infoFuture != null)
                    FutureBuilder<Map<String, dynamic>>(
                      future: infoFuture,
                      builder: (_, snap) {
                        if (!snap.hasData) return const SizedBox.shrink();
                        final badgeStage = badgeStageOfInfo(snap.data!);
                        final csam = canManage
                            ? CsamAdminView.fromInfo(snap.data!)
                            : null;
                        final mod = ChannelModerationView.fromInfo(snap.data!);
                        final until = canManage ? mod.objectionUntil : null;
                        // §16.4 "Reports": owner and admins settle an
                        // individual-post report (S446 P3).
                        final postReports = canManage
                            ? openPostReportsOf(snap.data!)
                            : const <OpenPostReport>[];
                        String fmt(DateTime at) => formatModerationInstant(at, locale);
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (snap.data!['tombstoned'] == true)
                              const Padding(
                                padding: EdgeInsets.only(bottom: 8),
                                child: ChannelTombstoneNotice(),
                              ),
                            if (badgeStage > 0)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: ChannelBadgeNotice(level: badgeStage),
                              ),
                            if (csam != null)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: CsamAppealPanel(
                                  view: csam,
                                  onAppeal: () => service.contestCsamHide(widget.conversationId),
                                  onChanged: () => setDialogState(() {}),
                                  formatInstant: fmt,
                                ),
                              ),
                            if (until != null)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: ObjectionPanel(
                                  until: until,
                                  onObject: () => service.fileObjection(widget.conversationId),
                                  onChanged: () => setDialogState(() {}),
                                  formatInstant: fmt,
                                ),
                              ),
                            if (mod.ownReports.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: OwnReportLines(view: mod),
                              ),
                            if (postReports.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: PostReportPanel(
                                  reports: postReports,
                                  onResolve: (id) => service.dismissPostReport(
                                      widget.conversationId, id),
                                  postText: (postId) {
                                    final msgs = service
                                            .conversations[widget.conversationId]
                                            ?.messages ??
                                        const <UiMessage>[];
                                    for (final m in msgs) {
                                      if (m.id.toLowerCase() == postId) return m.text;
                                    }
                                    return null;
                                  },
                                  onChanged: () => setDialogState(() {}),
                                ),
                              ),
                          ],
                        );
                      },
                    ),
                  if (currentChannel.description != null && currentChannel.description!.isNotEmpty) ...[
                    Text(currentChannel.description!,
                        style: Theme.of(context).textTheme.bodySmall),
                    const SizedBox(height: 8),
                  ],
                  if (!isOwner && currentChannel.isPublic)
                    TextButton.icon(
                      icon: const Icon(Icons.flag, size: 16, color: Colors.orange),
                      label: Text(locale.get('report_channel'),
                          style: const TextStyle(fontSize: 12)),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 32),
                      ),
                      onPressed: () {
                        Navigator.pop(ctx);
                        unawaited(_showReportChannelDialog(
                            context, service, widget.conversationId,
                            info: infoFuture));
                      },
                    ),
                  const Divider(),
                  if (isSysChannel) ...[
                    Text(locale.get('channel_public'),
                        style: Theme.of(context).textTheme.titleSmall),
                  ] else ...[
                    Text(locale.tr('members_count', {'count': '${currentChannel.members.length}'}),
                        style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 280),
                      child: ListView(
                        shrinkWrap: true,
                        // A list that fits leaves the swipe to the dialog.
                        physics: const ClampingScrollPhysics(),
                        children: currentChannel.members.values.map((m) {
                          final isSelf = m.nodeIdHex == service.nodeIdHex;
                          return ListTile(
                            dense: true,
                            leading: Icon(
                              m.role == 'owner' ? Icons.star : m.role == 'admin' ? Icons.shield : Icons.person,
                              size: 20,
                              color: m.role == 'owner' ? Colors.amber : m.role == 'admin' ? Theme.of(context).colorScheme.primary : null,
                            ),
                            title: Text('${m.displayName}${isSelf ? " (${locale.get('you')})" : ""}'),
                            subtitle: Text(
                              m.role == 'owner' ? locale.get('role_owner') : m.role == 'admin' ? locale.get('role_admin') : locale.get('role_subscriber'),
                              style: TextStyle(fontSize: 11, color: m.role == 'owner' ? Colors.amber.shade700 : null),
                            ),
                            trailing: !isSelf && canManage
                                ? PopupMenuButton<String>(
                                    iconSize: 18,
                                    padding: EdgeInsets.zero,
                                    onSelected: (action) async {
                                      if (action == 'remove') {
                                        await service.removeFromChannel(widget.conversationId, m.nodeIdHex);
                                        setDialogState(() {});
                                      } else if (action.startsWith('role_')) {
                                        final newRole = action.substring(5);
                                        await service.setChannelRole(widget.conversationId, m.nodeIdHex, newRole);
                                        setDialogState(() {});
                                      }
                                    },
                                    itemBuilder: (_) => [
                                      if (isOwner && m.role != 'admin')
                                        PopupMenuItem(value: 'role_admin', child: Row(children: [
                                          const Icon(Icons.shield, size: 18), const SizedBox(width: 8), Text(locale.get('make_admin')),
                                        ])),
                                      if (isOwner && m.role != 'subscriber')
                                        PopupMenuItem(value: 'role_subscriber', child: Row(children: [
                                          const Icon(Icons.person, size: 18), const SizedBox(width: 8), Text(locale.get('make_subscriber')),
                                        ])),
                                      if (isOwner)
                                        PopupMenuItem(value: 'role_owner', child: Row(children: [
                                          const Icon(Icons.star, size: 18, color: Colors.amber), const SizedBox(width: 8), Text(locale.get('transfer_ownership')),
                                        ])),
                                      if (canManage)
                                        PopupMenuItem(value: 'remove', child: Row(children: [
                                          const Icon(Icons.person_remove, size: 18, color: Colors.red),
                                          const SizedBox(width: 8),
                                          Text(locale.get('remove'), style: const TextStyle(color: Colors.red)),
                                        ])),
                                    ],
                                  )
                                : null,
                          );
                        }).toList(),
                      ),
                    ),
                  ],
                ],
              ),
              ),
            ),
            actions: [
              if (canManage && !isSysChannel)
                TextButton.icon(
                  icon: const Icon(Icons.person_add, size: 18),
                  label: Text(locale.get('invite')),
                  onPressed: () {
                    final candidates = service.acceptedContacts
                        .where((c) => !currentChannel.members.containsKey(c.nodeIdHex))
                        .toList();
                    if (candidates.isEmpty) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(locale.get('all_contacts_in_channel'))),
                      );
                      return;
                    }
                    showDialog(
                      context: context,
                      builder: (dlg) => AlertDialog(
                        title: Text(locale.get('invite_subscriber')),
                        content: SizedBox(
                          width: 280,
                          child: ListView(
                            shrinkWrap: true,
                            children: candidates.map((c) => ListTile(
                              leading: const Icon(Icons.person),
                              title: Text(shownContactName(c.displayName, locale)),
                              onTap: () async {
                                Navigator.pop(dlg);
                                await service.inviteToChannel(widget.conversationId, c.nodeIdHex);
                                if (dlg.mounted) setDialogState(() {});
                              },
                            )).toList(),
                          ),
                        ),
                        actions: [TextButton(onPressed: () => Navigator.pop(dlg), child: Text(locale.get('cancel')))],
                      ),
                    );
                  },
                ),
              // Every change in this dialog takes effect at once; this
              // button discards nothing, so it reads "close" (S420).
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(locale.get('close')),
              ),
              TextButton.icon(
                icon: Icon(Icons.exit_to_app, size: 18, color: Theme.of(context).colorScheme.error),
                style: TextButton.styleFrom(
                  foregroundColor: Theme.of(context).colorScheme.error,
                ),
                label: Text(locale.get('leave')),
                onPressed: () {
                  // Follow-up fix #U14 (symmetric to group leave): channel owner
                  // is warned before auto-transfer of the owner role. Transfer
                  // target logic mirrors CleonaService.leaveChannel (first
                  // admin, otherwise first remaining subscriber).
                  final bool iAmOwner = currentChannel.ownerNodeIdHex == service.nodeIdHex;
                  final Iterable<ChannelMemberInfo> others = currentChannel.members.values
                      .where((m) => m.nodeIdHex != service.nodeIdHex);
                  String? ownerWarning;
                  if (iAmOwner) {
                    if (others.isEmpty) {
                      ownerWarning = locale.get('leave_last_member_warning');
                    } else {
                      final ChannelMemberInfo target =
                          others.where((m) => m.role == 'admin').firstOrNull ?? others.first;
                      ownerWarning = locale.tr('leave_owner_warning', {'name': target.displayName});
                    }
                  }
                  showDialog(
                    context: ctx,
                    builder: (confirmCtx) => AlertDialog(
                      title: Text(locale.get('leave_channel_title')),
                      content: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(locale.tr('leave_confirm', {'name': currentChannel.name})),
                          if (ownerWarning != null) ...[
                            const SizedBox(height: 12),
                            Text(
                              ownerWarning,
                              style: TextStyle(color: Theme.of(context).colorScheme.error),
                            ),
                          ],
                        ],
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(confirmCtx),
                          child: Text(locale.get('cancel')),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                          onPressed: () {
                            Navigator.pop(confirmCtx);
                            Navigator.pop(ctx);
                            service.leaveChannel(widget.conversationId);
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (context.mounted) Navigator.pop(context);
                            });
                          },
                          child: Text(locale.get('leave')),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          );
        },
      ),
    );
  }

  /// Opening "Report channel" is an edge of the moderation channel like the
  /// channel search (§16.0 "The stock at an edge", owner S469 E-12): a report
  /// names a channel whose directory entry this device holds (§16.3), and
  /// the entry may lie at a neighbour only. Asked once per opening, never
  /// repeated. A failed call (the daemon is gone) is logged: uncaught it
  /// would open the crash popup.
  Future<void> _reportDialogOpened(ICleonaService service) async {
    try {
      await service.systemChannelApi.channelOpened(kChannelModeration);
    } catch (e) {
      debugPrint('[chat] report dialog: moderation channel not asked: $e');
    }
  }

  /// [info]: the answer the channel info has already asked for
  /// (`getChannelModerationInfo`) — the click asks nothing anew.
  Future<void> _showReportChannelDialog(
      BuildContext context, ICleonaService? service, String channelId,
      {Future<Map<String, dynamic>>? info}) async {
    if (service == null) return;
    unawaited(_reportDialogOpened(service)); // the dialog does not wait
    // §16.4 "Reports": only a post this device has a reference for can be
    // named (S472 H6). Without the answer the list stays unfiltered and the
    // service decides.
    Set<String>? withReference;
    try {
      final answer =
          await (info ?? service.getChannelModerationInfo(channelId));
      final ids = answer['evidencePostIds'];
      if (ids is List) {
        withReference = {
          for (final i in ids)
            if (i is String) i.toLowerCase()
        };
      }
    } catch (e) {
      debugPrint('[chat] report dialog: evidence references not read: $e');
    }
    if (!context.mounted) return;
    final locale = AppLocale.read(context);
    int selectedCategory = 0;
    // §16.4 evidence: 3-10 posts of this channel (S440 F14-1). Whether the
    // chosen category needs them is asked of `channelReportNeedsEvidence`.
    final evidenceCandidates = reportEvidenceCandidates(
        service.conversations[channelId]?.messages ?? const <UiMessage>[],
        withReference: withReference);
    final selectedEvidence = <String>{};
    final categories = [
      locale.get('report_cat_nsfw'),
      locale.get('report_cat_false'),
      locale.get('report_cat_drugs'),
      locale.get('report_cat_weapons'),
      locale.get('report_cat_csam'),
      locale.get('report_cat_other'),
    ];

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final category = ReportCategory.values[selectedCategory];
          final needsEvidence = channelReportNeedsEvidence(category);
          final canSend =
              channelReportEvidenceValid(category, selectedEvidence.length);
          return AlertDialog(
          title: Text(locale.get('report_channel')),
          content: SizedBox(
            width: 300,
            child: SingleChildScrollView(
              child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(locale.get('report_category'),
                    style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                RadioGroup<int>(
                  groupValue: selectedCategory,
                  onChanged: (v) => setDialogState(() => selectedCategory = v ?? 0),
                  child: Column(
                    children: List.generate(categories.length, (i) =>
                      RadioListTile<int>(
                        title: Text(categories[i], style: const TextStyle(fontSize: 14)),
                        value: i,
                        dense: true,
                      ),
                    ),
                  ),
                ),
                if (needsEvidence) ...[
                  const SizedBox(height: 8),
                  ReportEvidencePicker(
                    candidates: evidenceCandidates,
                    selected: selectedEvidence,
                    onToggle: (id, ticked) => setDialogState(() {
                      if (!ticked) {
                        selectedEvidence.remove(id);
                      } else if (selectedEvidence.length <
                          kChannelReportMaxEvidence) {
                        selectedEvidence.add(id);
                      }
                    }),
                  ),
                ],
              ],
            ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(locale.get('cancel')),
            ),
            FilledButton(
              onPressed: !canSend ? null : () async {
                Navigator.pop(ctx);
                // The ticked posts still listed, newest first. CSAM ticks
                // none: the newest posts the device holds go along, at most
                // 10, unseen (§16.4, D-143).
                final evidence = needsEvidence
                    ? evidenceCandidates
                        .map((m) => m.id)
                        .where(selectedEvidence.contains)
                        .toList()
                    : evidenceCandidates
                        .take(kChannelReportMaxEvidence)
                        .map((m) => m.id)
                        .toList();
                final outcome = await service.reportChannel(channelId, selectedCategory, evidence);
                if (!context.mounted) return;
                // S398-W4 (seam report B-9): the truth per outcome. Before, every
                // failure read "limit reached" and a report kept only on
                // this device read "submitted".
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(locale.get(switch (outcome) {
                    // S444 K5: the report is an object of the moderation
                    // channel now (§16.4 "Reports").
                    ChannelReportOutcome.fedIn => 'report_fed_in',
                    ChannelReportOutcome.notRegistered => 'report_not_registered',
                    ChannelReportOutcome.notInDirectory => 'report_not_in_directory',
                    ChannelReportOutcome.bondActive => 'report_bond_active',
                    // §16.4 "Reports": exactly one report per pseudonym counts
                    // per channel and category until a case of them closes —
                    // not the daily limit.
                    ChannelReportOutcome.alreadyReported => 'report_already_reported',
                    ChannelReportOutcome.rateLimited => 'report_limit_reached',
                    ChannelReportOutcome.notQualified => 'report_not_qualified',
                    ChannelReportOutcome.evidenceInvalid => 'report_evidence_hint',
                    ChannelReportOutcome.unavailable => 'report_not_sent',
                  }))),
                );
              },
              child: Text(locale.get('send')),
            ),
          ],
          );
        },
      ),
    );
  }

  /// §14.6.3 (S422), §13.5.2 (S445): the box at the top of this chat that
  /// names its older history held elsewhere, or nothing.
  Widget _buildOlderHistoryNotice(BuildContext context, ICleonaService service) {
    final all = service.reconcileView['olderHistory'];
    if (all is! List) return const SizedBox.shrink();
    final entry = all
        .whereType<Map>()
        .where((o) => o['conversationId'] == widget.conversationId)
        .firstOrNull;
    if (entry == null) return const SizedBox.shrink();
    final o = Map<String, dynamic>.from(entry);
    return OlderHistoryNotice(
      entry: o,
      onFetchHistory: () =>
          service.reconcileFetchHistoryOf(widget.conversationId),
      onFetchAttachments: () async {
        if (await showReconcileAttachmentsConsent(context, o)) {
          await service.reconcileFetchAttachmentsOf(widget.conversationId);
        }
      },
    );
  }

  Widget _buildConfigProposalBanner(BuildContext context, Conversation conv, ICleonaService? service) {
    final locale = AppLocale.read(context);
    final proposal = conv.pendingConfigProposal!;
    final changes = <String>[];
    if (proposal.allowDownloads != conv.config.allowDownloads) {
      changes.add('${locale.get('allow_downloads')}: ${proposal.allowDownloads ? locale.get('on') : locale.get('off')}');
    }
    if (proposal.allowForwarding != conv.config.allowForwarding) {
      changes.add('${locale.get('allow_forwarding')}: ${proposal.allowForwarding ? locale.get('on') : locale.get('off')}');
    }
    if (proposal.editWindowMs != conv.config.editWindowMs) {
      changes.add('${locale.get('edit_window_label')}: ${_formatEditWindow(context, proposal.editWindowMs)}');
    }
    if (proposal.expiryDurationMs != conv.config.expiryDurationMs) {
      changes.add('${locale.get('auto_delete_label')}: ${_formatExpiry(context, proposal.expiryDurationMs)}');
    }
    final summary = changes.isEmpty ? locale.get('chat_settings') : changes.join(', ');

    return MaterialBanner(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      content: Text(
        locale.tr('config_proposal_text', {'name': widget.displayName, 'summary': summary}),
        style: const TextStyle(fontSize: 13),
      ),
      leading: const Icon(Icons.tune, color: Colors.orange),
      actions: [
        TextButton(
          onPressed: () {
            service?.rejectConfigProposal(widget.conversationId);
          },
          child: Text(locale.get('reject')),
        ),
        FilledButton(
          onPressed: () {
            service?.acceptConfigProposal(widget.conversationId);
          },
          child: Text(locale.get('accept')),
        ),
      ],
    );
  }

  /// B-3 (v4_2 §16.2.2): "Joining is an explicit act of the invitee; only
  /// then are its group pairs formed." Until the user joins, members who are
  /// not contacts cannot reach them and are not reached.
  Widget _buildGroupJoinBanner(BuildContext context, ICleonaService service) {
    final locale = AppLocale.read(context);
    return MaterialBanner(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      content: Text(locale.get('group_join_banner'),
          style: const TextStyle(fontSize: 13)),
      leading: const Icon(Icons.group_add),
      actions: [
        FilledButton(
          onPressed: () => service.joinGroup(widget.conversationId),
          child: Text(locale.get('group_join')),
        ),
      ],
    );
  }

  void _showChatSettings(BuildContext context, ICleonaService? service) {
    final locale = AppLocale.read(context);
    if (service == null) return;
    final conv = service.conversations[widget.conversationId];
    if (conv == null) return;

    final defaultNotify = service.notificationSound.settings.defaultForType(
        isGroup: conv.isGroup, isChannel: conv.isChannel);
    bool notifyEnabled = conv.notificationsEnabled ?? defaultNotify;
    String? notifySoundName = conv.notificationSoundName;

    // For groups/channels, owner or admin can change config
    final group = service.groups[widget.conversationId];
    final channel = service.channels[widget.conversationId];
    final myGroupRole = group?.members[service.nodeIdHex]?.role;
    final myChannelRole = channel?.members[service.nodeIdHex]?.role;
    final canEditGroup = myGroupRole == 'owner' || myGroupRole == 'admin';
    final canEditChannel = myChannelRole == 'owner' || myChannelRole == 'admin';
    final canEdit = (!widget.isGroup && !widget.isChannel) || canEditGroup || canEditChannel;
    final isDm = !widget.isGroup && !widget.isChannel;

    // §14.7.4: receiver-side, unilateral, local. Deliberately NOT part of
    // `config` above — that one travels through the CHAT_CONFIG_UPDATE consent
    // flow (§14.7.1), where a DM partner could reject the change. Nobody gets
    // to veto this node's own visibility, so it is applied on its own path and
    // is NOT gated by `canEdit`: a plain group member must be able to set it
    // even though every other switch in this dialog is locked for them.
    // Channels are absent by design — CHANNEL_POST is not ack-worthy, so no
    // delivery signal exists there to withhold.
    final showDeliveryDisclosure = !widget.isChannel;
    // §9.4 "Automatic loading" (§24.4.5): local, at any time, not gated by
    // `canEdit` — it concerns collecting, not sending. A copy, so that
    // Cancel leaves the conversation as it is.
    final autoLoad = ChatAutoLoad.fromJson(conv.autoLoad?.toJson() ?? {});
    final autoLoadDeviates = !autoLoad.isEmpty;
    bool deliveryStatusVisible = !(widget.isGroup
        ? (group?.withholdDeliveryStatus ?? false)
        : (service.getContact(widget.conversationId)?.withholdDeliveryStatus ?? false));

    final config = ChatConfig(
      allowDownloads: conv.config.allowDownloads,
      allowForwarding: conv.config.allowForwarding,
      editWindowMs: conv.config.editWindowMs,
      expiryDurationMs: conv.config.expiryDurationMs,
      // Both were missing from the copy: the dialog then showed them as on
      // whatever the conversation held, and any save re-proposed them as on.
      readReceipts: conv.config.readReceipts,
      typingIndicators: conv.config.typingIndicators,
      announcementOnly: conv.config.announcementOnly,
    );

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Row(children: [
            const Icon(Icons.tune),
            const SizedBox(width: 8),
            Text(locale.get('chat_settings')),
          ]),
          content: SizedBox(
            width: 320,
            // A bare Column here overflows instead of scrolling: the dialog
            // already carries ten rows (four switches, two pickers, the
            // notification block plus its ringtone row, and the role hint),
            // which exceeds an AlertDialog's content height on a 768 px
            // window. What gets cut off is the bottom — including the Save
            // button — so the settings become unreachable rather than merely
            // ugly. Adding the §14.7.4 switch made a tight layout tighter.
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                SwitchListTile(
                  title: Text(locale.get('allow_downloads')),
                  subtitle: Text(locale.get('files_saveable')),
                  value: config.allowDownloads,
                  onChanged: canEdit ? (v) => setDialogState(() => config.allowDownloads = v) : null,
                ),
                SwitchListTile(
                  title: Text(locale.get('allow_forwarding')),
                  subtitle: Text(locale.get('messages_forwardable')),
                  value: config.allowForwarding,
                  onChanged: canEdit ? (v) => setDialogState(() => config.allowForwarding = v) : null,
                ),
                const Divider(),
                ListTile(
                  title: Text(locale.get('edit_window_label')),
                  subtitle: Text(_formatEditWindow(context, config.editWindowMs)),
                  trailing: canEdit ? PopupMenuButton<int>(
                    onSelected: (v) => setDialogState(() => config.editWindowMs = v == -1 ? null : v),
                    itemBuilder: (_) => [
                      PopupMenuItem(value: -1, child: Text(locale.get('default_1h'))),
                      PopupMenuItem(value: 5 * 60 * 1000, child: Text(locale.get('five_minutes'))),
                      PopupMenuItem(value: 15 * 60 * 1000, child: Text(locale.get('fifteen_minutes'))),
                      PopupMenuItem(value: 60 * 60 * 1000, child: Text(locale.get('one_hour'))),
                      PopupMenuItem(value: 0, child: Text(locale.get('disabled'))),
                    ],
                  ) : null,
                ),
                ListTile(
                  title: Text(locale.get('auto_delete_label')),
                  subtitle: Text(_formatExpiry(context, config.expiryDurationMs)),
                  trailing: canEdit ? PopupMenuButton<int>(
                    onSelected: (v) => setDialogState(() => config.expiryDurationMs = v == -1 ? null : v),
                    itemBuilder: (_) => [
                      PopupMenuItem(value: -1, child: Text(locale.get('off'))),
                      PopupMenuItem(value: 60 * 1000, child: Text(locale.get('one_minute'))),
                      PopupMenuItem(value: 5 * 60 * 1000, child: Text(locale.get('five_minutes'))),
                      PopupMenuItem(value: 60 * 60 * 1000, child: Text(locale.get('one_hour'))),
                      PopupMenuItem(value: 24 * 60 * 60 * 1000, child: Text(locale.get('one_day'))),
                      // S403 (owner decision 03.10.2026, V4): "7 Tage" is
                      // named "1 Woche", and 1 Monat, 1 Jahr and 3 Jahre
                      // follow — the presets of the auto-delete timer.
                      PopupMenuItem(
                          value: 7 * 24 * 60 * 60 * 1000,
                          child: Text(locale.get('one_week'))),
                      PopupMenuItem(
                          value: 30 * 24 * 60 * 60 * 1000,
                          child: Text(locale.get('one_month'))),
                      PopupMenuItem(
                          value: 365 * 24 * 60 * 60 * 1000,
                          child: Text(locale.get('one_year'))),
                      PopupMenuItem(
                          value: 3 * 365 * 24 * 60 * 60 * 1000,
                          child: Text(locale.get('three_years'))),
                    ],
                  ) : null,
                ),
                // §21.5.5 STO-4: while this node withholds its delivery
                // status, no read receipt goes out either (coupled in
                // `markConversationRead`). The switch shows that as off and
                // locked; the negotiated `config.readReceipts` itself stays
                // untouched, so no proposal results from it.
                SwitchListTile(
                  title: Text(locale.get('read_receipts')),
                  subtitle: Text(locale.get('read_status_visible')),
                  value: config.readReceipts &&
                      (!showDeliveryDisclosure || deliveryStatusVisible),
                  onChanged: canEdit &&
                          (!showDeliveryDisclosure || deliveryStatusVisible)
                      ? (v) => setDialogState(() => config.readReceipts = v)
                      : null,
                ),
                SwitchListTile(
                  title: Text(locale.get('typing_indicator')),
                  subtitle: Text(locale.get('shows_when_typing')),
                  value: config.typingIndicators,
                  onChanged: canEdit ? (v) => setDialogState(() => config.typingIndicators = v) : null,
                ),
                // §16.2.2: the owner (or an admin) decides between
                // discussion and announcement mode.
                if (widget.isGroup)
                  SwitchListTile(
                    title: Text(locale.get('announcement_mode')),
                    subtitle: Text(locale.get('announcement_mode_subtitle')),
                    value: config.announcementOnly,
                    onChanged: canEditGroup
                        ? (v) => setDialogState(() => config.announcementOnly = v)
                        : null,
                  ),
                const Divider(),
                if (showDeliveryDisclosure)
                  SwitchListTile(
                    title: Text(locale.get('delivery_receipts')),
                    subtitle: Text(locale.get('delivery_status_visible')),
                    value: deliveryStatusVisible,
                    // No `canEdit` guard — see §14.7.4 note above.
                    onChanged: (v) => setDialogState(() => deliveryStatusVisible = v),
                  ),
                ExpansionTile(
                  title: Text(locale.get('media_auto_download')),
                  initiallyExpanded: autoLoadDeviates,
                  children: autoDownloadRows(locale,
                      device: service.mediaSettings,
                      chat: autoLoad,
                      onChanged: () => setDialogState(() {})),
                ),
                const Divider(),
                SwitchListTile(
                  title: Text(locale.get('chat_notifications')),
                  subtitle: Text(locale.get('chat_notifications_subtitle')),
                  value: notifyEnabled,
                  onChanged: (v) => setDialogState(() => notifyEnabled = v),
                ),
                if (notifyEnabled)
                  ListTile(
                    title: Text(locale.get('chat_notification_sound')),
                    subtitle: Text(notifySoundName != null
                        ? Ringtone.fromName(notifySoundName!).displayName
                        : locale.get('default_sound')),
                    trailing: PopupMenuButton<String>(
                      onSelected: (v) {
                        final actual = v.isEmpty ? null : v;
                        setDialogState(() => notifySoundName = actual);
                        if (actual != null) {
                          service.previewRingtone(Ringtone.fromName(actual));
                        }
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(value: '', child: Text(locale.get('default_sound'))),
                        ...Ringtone.values.map((rt) =>
                          PopupMenuItem(value: rt.name, child: Text(rt.displayName))),
                      ],
                    ),
                  ),
                if (!canEdit && (widget.isGroup || widget.isChannel))
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      locale.get('only_owner_admin_can_change'),
                      style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.outline, fontStyle: FontStyle.italic),
                    ),
                  ),
                if (isDm)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      locale.get('dm_config_proposal_note'),
                      style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.outline, fontStyle: FontStyle.italic),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(locale.get('cancel')),
            ),
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                service.updateConversationNotifications(widget.conversationId,
                    enabled: notifyEnabled, soundName: notifySoundName);
                // §14.7.4: applied unconditionally, like the notification
                // settings above — it is this node's own preference, not a
                // negotiated conversation policy.
                if (showDeliveryDisclosure) {
                  service.setWithholdDeliveryStatus(
                      widget.conversationId, !deliveryStatusVisible);
                }
                if (jsonEncode(autoLoad.toJson()) !=
                    jsonEncode(conv.autoLoad?.toJson() ?? const {})) {
                  service.setChatAutoLoad(widget.conversationId, autoLoad);
                }
                // ONLY ON A REAL CHANGE — and the reason is not
                // economy (30.08.).
                //
                // For direct chats this is a PROPOSAL to the
                // other side, which appears there as a banner "Accept / Decline".
                // The call stood here unconditionally. Directly
                // above lies the secure/speed switch — a
                // ONE-SIDED, LOCAL choice (§12) that is not in
                // `ChatConfig` at all. Whoever only flipped it still sent the
                // other side a negotiation proposal: the
                // owner repeatedly got requests for changes that
                // he had never made.
                //
                // A local switch must not be able to reach the negotiation
                // path. The comparison is the place where
                // that is enforced — `ChatConfig` has value equality for it
                // since today; before, `!=` would have compared identity
                // and always returned `true`.
                //
                // And it costs: every proposal is a full
                // secure storage, in the field `m x R` = 18 control frames at
                // a drain of one cell per 8 s.
                if (canEdit && config != conv.config) {
                  service.updateChatConfig(widget.conversationId, config);
                }
              },
              child: Text(locale.get('save')),
            ),
          ],
        ),
      ),
    );
  }

  String _formatEditWindow(BuildContext context, int? ms) {
    final locale = AppLocale.read(context);
    if (ms == null) return locale.get('default_1h');
    if (ms == 0) return locale.get('disabled');
    if (ms < 60 * 1000) return locale.tr('unit_seconds_short', {'count': '${ms ~/ 1000}'});
    if (ms < 60 * 60 * 1000) return locale.tr('unit_minutes_short', {'count': '${ms ~/ (60 * 1000)}'});
    return locale.tr('unit_hours_short', {'count': '${ms ~/ (60 * 60 * 1000)}'});
  }

  String _formatExpiry(BuildContext context, int? ms) {
    final locale = AppLocale.read(context);
    if (ms == null) return locale.get('off');
    // The presets of the menu carry their own names (owner decision V4,
    // 03.10.2026) instead of "30 d" / "365 d" / "1095 d".
    if (ms == 7 * 24 * 60 * 60 * 1000) return locale.get('one_week');
    if (ms == 30 * 24 * 60 * 60 * 1000) return locale.get('one_month');
    if (ms == 365 * 24 * 60 * 60 * 1000) return locale.get('one_year');
    if (ms == 1095 * 24 * 60 * 60 * 1000) return locale.get('three_years');
    if (ms < 60 * 1000) return locale.tr('unit_seconds_short', {'count': '${ms ~/ 1000}'});
    if (ms < 60 * 60 * 1000) return locale.tr('unit_minutes_short', {'count': '${ms ~/ (60 * 1000)}'});
    if (ms < 24 * 60 * 60 * 1000) return locale.tr('unit_hours_short', {'count': '${ms ~/ (60 * 60 * 1000)}'});
    return locale.tr('unit_days_short', {'count': '${ms ~/ (24 * 60 * 60 * 1000)}'});
  }

  void _showAttachmentPicker(ICleonaService? service) {
    if (service == null) return;
    final locale = AppLocale.read(context);
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetCtx) {
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              ListTile(
                leading: const Icon(Icons.photo_library),
                title: Text(locale.get('pick_photo_video')),
                onTap: () { Navigator.pop(sheetCtx); _pickMedia(service); },
              ),
              ListTile(
                leading: const Icon(Icons.camera_alt),
                title: Text(locale.get('pick_camera')),
                onTap: () { Navigator.pop(sheetCtx); _captureFromCamera(service); },
              ),
              ListTile(
                leading: const Icon(Icons.insert_drive_file),
                title: Text(locale.get('pick_file')),
                onTap: () { Navigator.pop(sheetCtx); _pickFile(service); },
              ),
            ],
          ),
        );
      },
    );
  }

  // ══ ONE WAY OUT, AND NO MODE QUESTION ANY MORE (S389) ══════════════
  //
  // ALL ways in which a file leaves this screen run
  // via [_sendMedium] — attach, camera, file picker, voice note,
  // paste from the clipboard and the drop area. The ONE
  // funnel stays: it is the place where a later question per
  // §24.4.5 hangs exactly once, instead of at six call sites.
  //
  // THE ONE QUESTION (§12.1, §24.4.5, D-29): a file that does not fit lane 1
  // takes lane 2 or 3, which are visible, linkable events (B-29). It is asked
  // for this file only, and without a yes nothing is sent. The question is
  // [mediaLaneConsentFor] — the same gate "Share" and "Forward" ask through.

  /// Hands [path] in; asks first where the file leaves lane 1.
  ///
  /// S401: THE ONE PLACE AT WHICH THE SURFACE'S OWN PLAINTEXT GOES. A
  /// recording, a pasted clipboard item, and on Android/iOS the copy a
  /// picker or the camera laid into the app's cache are message content in
  /// a plain file. `sendMediaMessage` returns after the service has read
  /// the file and laid the attachment down sealed under `media/` — from
  /// then on the plain file has no purpose; and if the question is
  /// declined or the send refused, the operation is over as well.
  /// `discardSurface` deletes only inside the surface's transient
  /// directories: a file the user picked on a desktop stays untouched.
  Future<void> _sendMedium(ICleonaService service, String path) async {
    try {
      final size = await File(path).length();
      if (!mounted) return;
      final consent = await mediaLaneConsentFor(context,
          length: size, isGroup: widget.isGroup || widget.isChannel);
      if (consent == null) return;
      await service.sendMediaMessage(widget.conversationId, path,
          consent: consent);
    } finally {
      TransientFiles.discardSurface(path);
    }
  }

  Future<void> _pickMedia(ICleonaService service) async {
    final String? path;
    try {
      path = await pickMediaPath(PickMediaKind.imageOrVideo);
    } on MediaExportFailed catch (e) {
      // iOS: the video could not be brought into the form every platform
      // plays (S462 E-3); nothing is sent, the user is told.
      CLogger.get('pick_media', profileDir: AppPaths.dataDir)
          .warn('media export failed: ${e.code}');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content:
              Text(AppLocale.read(context).get('pick_video_convert_failed'))));
      return;
    }
    if (path == null) return;
    await _sendMedium(service, path);
    _scrollToBottom();
  }

  Future<void> _captureFromCamera(ICleonaService service) async {
    final picker = ImagePicker();
    final photo = await picker.pickImage(source: ImageSource.camera);
    if (photo == null) return;
    await _sendMedium(service, photo.path);
    _scrollToBottom();
  }

  Future<void> _pickFile(ICleonaService service) async {
    // S419 diagnostics (RCA `S419-RCA-19W01-VOLL.md` D1, WIN 19.W01): how
    // long the platform file dialog takes — on Windows its window opened but
    // stayed unpainted for 15 s and more. Two lines, no change of behaviour.
    final log = CLogger.get('filepicker', profileDir: AppPaths.dataDir);
    final sw = Stopwatch()..start();
    log.info('pickFiles: calling the platform dialog');
    final result = await FilePicker.platform.pickFiles();
    log.info('pickFiles: returned after ${sw.elapsedMilliseconds} ms, '
        'files=${result?.files.length ?? 0}');
    if (result == null || result.files.isEmpty) return;
    final path = result.files.first.path;
    if (path == null) return;
    await _sendMedium(service, path);
    _scrollToBottom();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _saveEdit(ICleonaService? service) async {
    final newText = _textController.text.trim();
    final msgId = _editingMessageId;
    if (newText.isEmpty || service == null || msgId == null) return;
    if (_isDeletedContactChat(service)) return; // §15.7: read-only archive
    if (_isRemovedFromGroup(service)) return; // §16.2.2 (S403, V2): removed

    final unchanged = newText == _editingOriginalText?.trim();
    _cancelEdit();
    // S410 B1-1: an edit without a change ends the edit mode and sends
    // nothing — no packet, no "(edited)" mark at either side.
    if (unchanged) return;
    // Fire-and-forget: don't block UI
    service.editMessage(widget.conversationId, msgId, newText).catchError((e) {
      debugPrint('Edit failed: $e');
      return false;
    });
  }

  Future<void> _startGroupCall(BuildContext context, CleonaAppState appState) async {
    final service = appState.service;
    if (service == null) return;

    final gcInfo = await service.startGroupCall(widget.conversationId);
    if (gcInfo != null && context.mounted) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ChangeNotifierProvider.value(
            value: appState,
            child: GroupCallScreen(
              callInfo: gcInfo,
              groupName: widget.displayName,
            ),
          ),
        ),
      );
    }
  }

  Future<void> _startCall(BuildContext context, CleonaAppState appState, {bool video = false}) async {
    final service = appState.service;
    if (service == null) return;
    if (_isDeletedContactChat(service)) return; // §15.7: read-only archive

    final callInfo = await service.startCall(widget.conversationId, video: video);
    if (callInfo != null && context.mounted) {
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => ChangeNotifierProvider.value(
            value: appState,
            child: CallScreen(
              callInfo: callInfo,
              peerDisplayName: widget.displayName,
            ),
          ),
        ),
      );
    }
  }

  Future<void> _send(ICleonaService? service) async {
    final text = _textController.text.trim();
    if (text.isEmpty || service == null) return;
    if (_isDeletedContactChat(service)) return; // §15.7: read-only archive
    if (_isRemovedFromGroup(service)) return; // §16.2.2 (S403, V2): removed

    _textController.clear();

    // Capture reply state before clearing
    final replyMsg = _replyingToMessage;
    if (_replyingToMessage != null) {
      setState(() { _replyingToMessage = null; });
    }

    // Fire-and-forget: don't block UI waiting for crypto + network
    final Future<void> sendFuture;
    if (widget.isChannel) {
      sendFuture = service.sendChannelPost(widget.conversationId, text);
    } else if (widget.isGroup) {
      sendFuture = service.sendGroupTextMessage(
        widget.conversationId, text,
        replyToMessageId: replyMsg?.id,
        replyToText: replyMsg != null ? (replyMsg.text.length > 200 ? replyMsg.text.substring(0, 200) : replyMsg.text) : null,
        replyToSender: replyMsg == null || replyMsg.isOutgoing ? null : _getSenderName(replyMsg, service),
      );
    } else {
      sendFuture = service.sendTextMessage(
        widget.conversationId, text,
        replyToMessageId: replyMsg?.id,
        replyToText: replyMsg != null ? (replyMsg.text.length > 200 ? replyMsg.text.substring(0, 200) : replyMsg.text) : null,
        replyToSender: replyMsg == null || replyMsg.isOutgoing ? null : _getSenderName(replyMsg, service),
      ).then((_) {});
    }
    // Log errors but don't block UI
    sendFuture.catchError((e) {
      debugPrint('Send failed: $e');
    });

    // Scroll to bottom after message appears
    _scrollToBottomAfterBuild();
  }

  // ── Voice Recording ──────────────────────────────────────────────
  /// S410 C2-9: a recording that cannot start says so. It used to fail
  /// silently: on Linux `record_linux` runs the programs `parecord` and
  /// `ffmpeg`; without `parecord` `Process.start` threw, nothing caught it,
  /// and the tap on the microphone did nothing visible.
  Future<void> _startRecording() async {
    final locale = AppLocale.read(context);
    // `record_linux` starts `ffmpeg` without awaiting it — a missing ffmpeg
    // never reaches the catch below. Both programs are therefore looked up
    // before the start, and the message names what is missing.
    if (Platform.isLinux) {
      final missing = missingLinuxRecorderPrograms(
          Platform.environment['PATH'] ?? '',
          (p) => File(p).existsSync());
      if (missing.isNotEmpty) {
        debugPrint('[chat] voice recording unavailable, missing: '
            '${missing.join(', ')}');
        _showRecordingUnavailable(locale, missing);
        return;
      }
    }
    try {
      if (!await _recorder.hasPermission()) {
        _showRecordingUnavailable(locale, const []);
        return;
      }
      // The recording is the spoken message in plaintext. It lies in the
      // surface's transient directory — not in the system temp directory,
      // which on Linux every account of the machine can read — and goes at
      // the end of the operation (send, cancel, leaving the chat); what a
      // crash leaves is cleared at the next start of the surface.
      final path = TransientFiles.surfacePath(
          'voice_${DateTime.now().millisecondsSinceEpoch}.m4a');
      _recordingPath = path;
      await _recorder.start(const RecordConfig(encoder: AudioEncoder.aacLc), path: path);
      if (!mounted) return;
      setState(() {
        _isRecording = true;
        _recordingStartedAt = DateTime.now();
        _recordingDuration = Duration.zero;
      });
      _recordingTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) {
          setState(() {
            _recordingDuration = DateTime.now().difference(_recordingStartedAt!);
          });
        }
      });
    } catch (e) {
      debugPrint('[chat] voice recording could not start: $e');
      // No recording exists; the reserved path has no purpose.
      TransientFiles.discardSurface(_takeRecordingPath());
      final program = e is ProcessException ? e.executable : null;
      _showRecordingUnavailable(locale, [?program]);
    }
  }

  /// [missing]: the programs the system lacks (Linux), or empty when the
  /// cause is not a missing program.
  void _showRecordingUnavailable(AppLocale locale, List<String> missing) {
    if (!mounted) return;
    final text = missing.isEmpty
        ? locale.get('voice_record_unavailable')
        : locale.tr('voice_record_programs_missing', {
            'programs': missing.join(', '),
            'packages': missing.map(linuxRecorderPackageOf).toSet().join(', '),
          });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), duration: const Duration(seconds: 8)),
    );
  }

  /// Hands the file of the recording in progress to the caller, who from
  /// then on answers for it. `null` if no recording was started.
  String? _takeRecordingPath() {
    final path = _recordingPath;
    _recordingPath = null;
    return path;
  }

  Future<void> _stopAndSendRecording(ICleonaService? service) async {
    _recordingTimer?.cancel();
    final stopped = await _recorder.stop();
    final path = _takeRecordingPath() ?? stopped;
    setState(() => _isRecording = false);
    // §15.7: read-only archive — the mic button that starts a recording is
    // already hidden in this state, but stopping still needs to happen
    // above; only the send is skipped. §16.2.2 (S403, V2): a removed
    // member sends nothing either.
    if (path != null &&
        service != null &&
        !_isDeletedContactChat(service) &&
        !_isRemovedFromGroup(service)) {
      // [_sendMedium] discards the file after the hand-over.
      await _sendMedium(service, path);
      _scrollToBottomAfterBuild();
    } else {
      // Not sent: the recording has no purpose any more.
      TransientFiles.discardSurface(path);
    }
  }

  void _cancelRecording() async {
    _recordingTimer?.cancel();
    final stopped = await _recorder.stop();
    // Cancelled: the spoken message must not stay behind as a file.
    TransientFiles.discardSurface(_takeRecordingPath() ?? stopped);
    setState(() => _isRecording = false);
  }

  // ── Clipboard Paste (Ctrl+V or paste button) ──────────────────
  Future<void> _pasteFromClipboard(ICleonaService? service) async {
    if (service == null) return;
    // §15.7: read-only archive — the paste-button is hidden, but Ctrl+V is
    // bound on the input field's focus node (`_handleInputKeyEvent`), which
    // this same read-only state also removes from the tree; this check is
    // the actual gate, the missing focus node is only why it can't fire.
    // §16.2.2 (S403, V2): the same for a group this device was removed from.
    if (_isDeletedContactChat(service) || _isRemovedFromGroup(service)) {
      return;
    }

    final content = await ClipboardHelper.getContent();

    if (content.isEmpty) {
      if (mounted) {
        final locale = AppLocale.read(context);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(locale.get('clipboard_empty'))),
        );
      }
      return;
    }

    // Text content: insert into TextField (let system handle it for Ctrl+V)
    if (content.isText) {
      if (content.text != null) {
        final tc = _textController;
        final sel = tc.selection;
        final text = tc.text;
        if (sel.isValid) {
          tc.text = text.replaceRange(sel.start, sel.end, content.text!);
          tc.selection = TextSelection.collapsed(offset: sel.start + content.text!.length);
        } else {
          tc.text = text + content.text!;
          tc.selection = TextSelection.collapsed(offset: tc.text.length);
        }
      }
      return;
    }

    // Binary content: show confirmation dialog with preview
    //
    // On Android the clipboard item already lies as a copy in the app's
    // cache at this point (it is what the preview shows). Declining the
    // paste ends the operation, so the copy goes; on a desktop
    // `content.filePath` is the user's own file and `discardSurface`
    // leaves it alone.
    if (!mounted) {
      TransientFiles.discardSurface(content.filePath);
      return;
    }
    final confirmed = await _showPasteConfirmDialog(content);
    if (confirmed != true || !mounted) {
      TransientFiles.discardSurface(content.filePath);
      return;
    }

    final tmpPath = await ClipboardHelper.saveToTempFile(content);
    if (tmpPath != null) {
      await _sendMedium(service, tmpPath);
      _scrollToBottomAfterBuild();
    }
  }

  Future<bool?> _showPasteConfirmDialog(ClipboardContent content) {
    final locale = AppLocale.read(context);

    // Determine type label and icon
    String typeLabel;
    IconData typeIcon;
    if (content.isImage) {
      typeLabel = locale.get('clipboard_image');
      typeIcon = Icons.image;
    } else if (content.isVideo) {
      typeLabel = locale.get('clipboard_video');
      typeIcon = Icons.videocam;
    } else if (content.isAudio) {
      typeLabel = locale.get('clipboard_audio');
      typeIcon = Icons.audiotrack;
    } else {
      typeLabel = locale.get('clipboard_file');
      typeIcon = Icons.insert_drive_file;
    }

    // Build image preview widget (from binary data or from file path)
    Widget? previewWidget;
    if (content.isImage) {
      if (content.data != null) {
        previewWidget = Image.memory(
          content.data!,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => const Icon(Icons.broken_image, size: 48),
        );
      } else if (content.filePath != null) {
        previewWidget = Image.file(
          File(content.filePath!),
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => const Icon(Icons.broken_image, size: 48),
        );
      }
    }

    return showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('paste_confirm_title')),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Image preview (from memory or file)
            if (previewWidget != null)
              Container(
                constraints: const BoxConstraints(maxHeight: 200, maxWidth: 300),
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Theme.of(ctx).dividerColor),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: previewWidget,
                ),
              ),
            // Type + size
            Row(
              children: [
                Icon(typeIcon, size: 20, color: Theme.of(ctx).colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('$typeLabel — ${content.sizeLabel}', overflow: TextOverflow.ellipsis),
                ),
              ],
            ),
            // Filename (especially useful for file-manager copies)
            if (content.suggestedFilename != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  children: [
                    const SizedBox(width: 28),
                    Expanded(
                      child: Text(
                        content.suggestedFilename!,
                        style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.outline),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            // MIME type
            if (content.mimeType != null)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Row(
                  children: [
                    const SizedBox(width: 28),
                    Text(
                      content.mimeType!,
                      style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.outline),
                    ),
                  ],
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(locale.get('cancel')),
          ),
          FilledButton.icon(
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.send, size: 18),
            label: Text(locale.get('paste_confirm_send')),
          ),
        ],
      ),
    );
  }

  /// True if the scroll viewport is already at (or close to) the bottom.
  /// Returns `true` when the controller has no clients yet — that path is
  /// only hit during the very first render, where the desired behaviour is
  /// "scroll down" anyway.
  bool _isNearBottom() {
    if (!_scrollController.hasClients) return true;
    final pos = _scrollController.position;
    // 160px window: covers one bubble worth of slack so a user still counts as
    // "at bottom" right after sending a message, even if the new bubble
    // hasn't fully laid out yet.
    return pos.maxScrollExtent - pos.pixels < 160;
  }

  /// Scroll to the bottom after the next frame. ListView.builder lazily
  /// materialises items, so a single animateTo(maxScrollExtent) only reaches
  /// the extent of items that were built for the current viewport — not the
  /// real end of a long history. The repeated jumpTo below re-anchors at the
  /// bottom as more items build during each jump, until maxScrollExtent
  /// stabilises or the retry budget is exhausted.
  void _scrollToBottomAfterBuild() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) return;
      _jumpToBottomRepeatedly(remainingAttempts: 8);
    });
  }

  void _jumpToBottomRepeatedly({required int remainingAttempts}) {
    if (!mounted || !_scrollController.hasClients) return;
    _suppressScrollNav = true;
    final before = _scrollController.position.maxScrollExtent;
    _scrollController.jumpTo(before);
    if (remainingAttempts <= 0) {
      _suppressScrollNav = false;
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) {
        _suppressScrollNav = false;
        return;
      }
      final after = _scrollController.position.maxScrollExtent;
      if (after > before + 0.5) {
        _jumpToBottomRepeatedly(remainingAttempts: remainingAttempts - 1);
      } else {
        _scrollController.jumpTo(after);
        _suppressScrollNav = false;
        // Content that grows later (images that load after the jump) is
        // followed by _onScrollMetricsChanged, not by a timed recheck.
      }
    });
  }

  /// Follows a growth of the content extent that comes without a change of
  /// the scroll offset. Such a growth notifies no scroll listener (Flutter
  /// SDK, class documentation of ScrollPosition); the scrollable reports it
  /// as a [ScrollMetricsNotification] after the frame. A reader who stood at
  /// the end stays at the end; any other reader keeps the position, and the
  /// jump-down button is evaluated against the new distance.
  /// S419-RCA-37W03.md 37W03-A: after a restart the image bubbles get their
  /// height only when the media reader has delivered the picture, after the
  /// jump to the end, and the newest messages ended below the input field.
  bool _onScrollMetricsChanged(ScrollMetricsNotification notification) {
    // Only the message list itself, not a scrollable inside a bubble.
    if (notification.depth != 0) return false;
    final extent = notification.metrics.maxScrollExtent;
    final previous = _lastSeenMaxExtent;
    _lastSeenMaxExtent = extent;
    // The notification also comes for every offset change; those are the
    // scroll listener's business.
    if ((extent - previous).abs() <= 0.5) return false;
    if (!mounted || !_scrollController.hasClients) return false;
    if (extent > previous && _stickToBottom && !_isSearching) {
      // Dispatched from a microtask after the frame, outside build and
      // layout, so the jump may happen here; it schedules the next frame.
      _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
    } else {
      _onScrollChanged();
    }
    return false;
  }

  void _onScrollChanged() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final distFromBottom = pos.maxScrollExtent - pos.pixels;
    // Kept up to date also while a jump suppresses the button logic: the
    // jump itself is what puts the reader at the end.
    _stickToBottom = distFromBottom < _jumpDownHideDistance;
    if (_suppressScrollNav) return;
    final isShowing = _scrollNavNotifier.value;
    // Hysteresis: show at 200px, hide at 80px — prevents rapid toggling
    // when the user scrolls near the threshold.
    // The badge base is kept when an arrival below the viewport already set
    // it (build()), and dropped whenever the reader is back at the end.
    if (!isShowing && distFromBottom >= _jumpDownShowDistance) {
      if (_messageCountWhenScrolledUp < 0) {
        _messageCountWhenScrolledUp = _lastRenderedMessageCount;
      }
      _scrollNavNotifier.value = true;
    } else if (distFromBottom < _jumpDownHideDistance) {
      if (isShowing) {
        _boundaryNav.reset();
        _scrollNavNotifier.value = false;
      }
      _messageCountWhenScrolledUp = -1;
    }
  }

  void _scrollToPrevMessage() =>
      _boundaryNav.step(_scrollController, forward: false);

  void _scrollToNextMessage() =>
      _boundaryNav.step(_scrollController, forward: true);

  Widget _buildScrollNavOverlay(BuildContext context, int messageCount) {
    final cs = Theme.of(context).colorScheme;
    final newCount = (_messageCountWhenScrolledUp > 0)
        ? (messageCount - _messageCountWhenScrolledUp).clamp(0, 999)
        : 0;

    Widget navButton(IconData icon, double size, VoidCallback onPressed) {
      return Material(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.9),
        shape: const CircleBorder(),
        elevation: 2,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox(
            width: size,
            height: size,
            child: Icon(icon, size: size * 0.55, color: cs.onSurface),
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (messageCount > 3) ...[
          navButton(Icons.keyboard_arrow_up, 32, _scrollToPrevMessage),
          const SizedBox(height: 4),
          navButton(Icons.keyboard_arrow_down, 32, _scrollToNextMessage),
          const SizedBox(height: 4),
        ],
        Stack(
          clipBehavior: Clip.none,
          children: [
            Material(
              color: cs.primaryContainer.withValues(alpha: 0.9),
              shape: const CircleBorder(),
              elevation: 4,
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () {
                  _boundaryNav.reset();
                  _messageCountWhenScrolledUp = -1;
                  _scrollNavNotifier.value = false;
                  _jumpToBottomRepeatedly(remainingAttempts: 4);
                },
                child: SizedBox(
                  width: 40,
                  height: 40,
                  child: Icon(Icons.keyboard_double_arrow_down,
                      size: 22, color: cs.onPrimaryContainer),
                ),
              ),
            ),
            if (newCount > 0)
              Positioned(
                top: -4,
                right: -4,
                // Its own node in the accessibility tree (S429 run 5, AVM
                // 60.A06, S429-RCA-L5-23A01-60A06.md): without it the count
                // was merged into the clickable node of the whole message
                // area ([0,357][1080,2166]) — a screen reader did not name
                // it at the button, and the test's reader did not find it.
                child: Semantics(
                  container: true,
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                    decoration: BoxDecoration(
                      color: cs.primary,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '$newCount',
                      style: TextStyle(
                        color: cs.onPrimary,
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

// ── Video Player Widget ──────────────────────────────────────────
class _VideoPlayerWidget extends StatefulWidget {
  final String filePath;

  /// S362: goes as `Content-Type` to the player. The loopback URL
  /// carries no file extension from which it could read the container.
  final String? mimeType;
  const _VideoPlayerWidget({required this.filePath, this.mimeType});
  @override
  State<_VideoPlayerWidget> createState() => _VideoPlayerWidgetState();
}

class _VideoPlayerWidgetState extends State<_VideoPlayerWidget> {
  late VideoPlayerController _controller;
  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    // S362: `networkUrl` instead of `file`. `video_player` requests
    // `Range` excerpts when seeking; `MediaVault` answers them and
    // decrypts only the touched frames in doing so.
    _controller = VideoPlayerController.networkUrl(Uri.parse(
        _mediaUrl(widget.filePath, widget.mimeType) ?? widget.filePath))
      ..initialize().then((_) {
        if (mounted) setState(() => _initialized = true);
      });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_initialized) {
      return Container(
        width: 240, height: 135,
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }

    final aspect = _controller.value.aspectRatio;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: 240,
        height: 240 / aspect,
        child: Stack(
          alignment: Alignment.center,
          children: [
            VideoPlayer(_controller),
            // Play/Pause overlay
            GestureDetector(
              onTap: () {
                setState(() {
                  _controller.value.isPlaying ? _controller.pause() : _controller.play();
                });
              },
              child: AnimatedOpacity(
                opacity: _controller.value.isPlaying ? 0.0 : 1.0,
                duration: const Duration(milliseconds: 200),
                child: Container(
                  decoration: const BoxDecoration(
                    color: Colors.black45,
                    shape: BoxShape.circle,
                  ),
                  padding: const EdgeInsets.all(12),
                  child: Icon(
                    _controller.value.isPlaying ? Icons.pause : Icons.play_arrow,
                    color: Colors.white, size: 32,
                  ),
                ),
              ),
            ),
            // Duration bottom bar
            Positioned(
              bottom: 0, left: 0, right: 0,
              child: VideoProgressIndicator(_controller, allowScrubbing: true,
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── Audio Player Widget ──────────────────────────────────────────
class _AudioPlayerWidget extends StatefulWidget {
  final String filePath;
  final bool isVoice;
  final String? filename;

  /// S362: goes as `Content-Type` to the player — see
  /// [_VideoPlayerWidget.mimeType].
  final String? mimeType;
  const _AudioPlayerWidget({required this.filePath, this.isVoice = false,
      this.filename, this.mimeType});
  @override
  State<_AudioPlayerWidget> createState() => _AudioPlayerWidgetState();
}

class _AudioPlayerWidgetState extends State<_AudioPlayerWidget> {
  /// S362: see [_VideoPlayerWidget.mimeType].
  String? get _url => _mediaUrl(widget.filePath, widget.mimeType);

  static final bool _justAudioSupported = Platform.isAndroid || Platform.isIOS || Platform.isMacOS;
  late final AudioPlayer? _player = _justAudioSupported ? AudioPlayer() : null;
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  bool _playing = false;

  // Linux/Windows fallback: ffplay process-based player.
  Process? _ffplayProcess;
  Timer? _positionTimer;
  DateTime? _playStartedAt;
  Duration _playStartOffset = Duration.zero;

  @override
  void initState() {
    super.initState();
    if (_justAudioSupported) {
      _initJustAudio();
    } else {
      _probeDesktopDuration();
    }
  }

  void _initJustAudio() {
    final player = _player;
    if (player == null) return;
    // S362: `setUrl` instead of `setFilePath`.
    player.setUrl(_url ?? widget.filePath).then((duration) {
      if (mounted && duration != null) setState(() => _duration = duration);
    }).catchError((_) {});
    player.positionStream.listen((p) {
      if (mounted) setState(() => _position = p);
    });
    player.playerStateStream.listen((state) {
      if (mounted) {
        setState(() => _playing = state.playing);
        if (state.processingState == ProcessingState.completed) {
          player.seek(Duration.zero);
          player.pause();
        }
      }
    });
  }

  Future<void> _probeDesktopDuration() async {
    if (Platform.isWindows) {
      // S422 WIN 33a.W02: Windows has no `ffprobe`; the bundled player reads
      // the loopback URL through Media Foundation (§27.7).
      try {
        final result = await Process.run(
          NotificationSoundService.windowsPlayerPath(AppPaths.bundleDir),
          NotificationSoundService.windowsMediaProbeArgs(
              _url ?? widget.filePath),
        );
        if (!mounted) return;
        final d = NotificationSoundService.parseWindowsMediaProbe(
            result.stdout as String);
        if (d != null) {
          setState(() => _duration = d);
        } else {
          debugPrint('[audio] cleona-play --probe exit ${result.exitCode}');
        }
      } catch (e) {
        debugPrint('[audio] cleona-play --probe failed: $e');
      }
      return;
    }
    try {
      // S362: the loopback URL instead of the path — `ffprobe` reads no
      // `.cmenc`. On the argument list as a leak point: see `MediaVault`.
      final result = await Process.run('ffprobe', [
        '-v', 'error', '-show_entries', 'format=duration',
        '-of', 'default=nw=1:nk=1',
        _url ?? widget.filePath,
      ]);
      if (!mounted) return;
      final seconds = double.tryParse((result.stdout as String).trim());
      if (seconds != null && seconds > 0) {
        setState(() => _duration = Duration(milliseconds: (seconds * 1000).round()));
      }
    } catch (_) {}
  }

  Future<void> _desktopPlay() async {
    await _desktopStop();
    final ssArg = _playStartOffset.inMilliseconds > 0
        ? ['-ss', '${_playStartOffset.inSeconds}.${(_playStartOffset.inMilliseconds % 1000).toString().padLeft(3, '0')}']
        : <String>[];
    try {
      _ffplayProcess = Platform.isWindows
          // S422 WIN 33a.W02: the bundled player (Media Foundation), §27.7.
          ? await Process.start(
              NotificationSoundService.windowsPlayerPath(AppPaths.bundleDir),
              NotificationSoundService.windowsMediaPlayArgs(
                  _url ?? widget.filePath, _playStartOffset),
            )
          : await Process.start(
              'ffplay',
              ['-nodisp', '-autoexit', '-loglevel', 'error', ...ssArg,
                _url ?? widget.filePath],
            );
      _playStartedAt = DateTime.now();
      // Measurement S453 NT2-2/NT2-1: start and end of the player in the log
      // file (debugPrint reaches no file on Windows). No path, no URL.
      final player = _ffplayProcess!;
      final startedAt = _playStartedAt!;
      _log.info('desktop player started (pid ${player.pid}, '
          'offset ${_playStartOffset.inMilliseconds} ms)');
      // cleona-play names a stop at a type change on stderr (numbers only);
      // ffplay's stderr may carry the loopback URL and is not read.
      final stderrBytes = <int>[];
      if (Platform.isWindows) {
        player.stderr.listen((chunk) {
          if (stderrBytes.length < _playerStderrMaxBytes) {
            stderrBytes.addAll(chunk);
          }
        }, onError: (_) {}, cancelOnError: true);
      }
      setState(() => _playing = true);
      _positionTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
        if (!mounted || _playStartedAt == null) return;
        final elapsed = DateTime.now().difference(_playStartedAt!) + _playStartOffset;
        if (elapsed >= _duration && _duration > Duration.zero) {
          _desktopStop();
          setState(() { _position = Duration.zero; _playStartOffset = Duration.zero; });
        } else {
          setState(() => _position = elapsed);
        }
      });
      player.exitCode.then((code) {
        // A player that ends with an error leaves a line — S422: the missing
        // player on Windows left none, and the position just stood at 00:00.
        if (code != 0) debugPrint('[audio] desktop player exit $code');
        final detail = _playerStderrDetail(stderrBytes);
        _log.info('desktop player exit $code after '
            '${DateTime.now().difference(startedAt).inMilliseconds} ms'
            '${detail.isEmpty ? '' : ' — stderr: $detail'}');
        if (!mounted) return;
        _positionTimer?.cancel();
        if (_playing) setState(() { _playing = false; _position = Duration.zero; _playStartOffset = Duration.zero; });
      });
    } catch (e) {
      debugPrint('[audio] desktop player could not be started: $e');
      // Only the type: the exception text would carry the argument list
      // (loopback URL).
      _log.warn('desktop player could not be started: ${e.runtimeType}');
    }
  }

  // Measurement S453: log file of the desktop player (pattern of the
  // `clipboard` logger above, no identity reference -> AppPaths.dataDir).
  static final _log = CLogger.get('audio', profileDir: AppPaths.dataDir);

  /// Upper bound of the player's stderr kept for the exit line.
  static const int _playerStderrMaxBytes = 2048;

  /// [bytes] of the player's stderr as one trimmed line, at most 600 chars.
  static String _playerStderrDetail(List<int> bytes) {
    if (bytes.isEmpty) return '';
    final text = utf8
        .decode(bytes, allowMalformed: true)
        .trim()
        .replaceAll(RegExp(r'\s*[\r\n]+\s*'), ' | ');
    return text.length <= 600 ? text : '${text.substring(0, 600)}…';
  }

  Future<void> _desktopStop() async {
    _positionTimer?.cancel();
    _positionTimer = null;
    final proc = _ffplayProcess;
    _ffplayProcess = null;
    if (proc != null) {
      if (_playStartedAt != null) {
        _playStartOffset = DateTime.now().difference(_playStartedAt!) + _playStartOffset;
      }
      proc.kill();
    }
    _playStartedAt = null;
    if (mounted) setState(() => _playing = false);
  }

  @override
  void dispose() {
    _player?.dispose();
    _positionTimer?.cancel();
    _ffplayProcess?.kill();
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  void _onPlayPause() {
    if (_justAudioSupported) {
      _playing ? _player?.pause() : _player?.play();
    } else {
      _playing ? _desktopStop() : _desktopPlay();
    }
  }

  void _onSeek(double v) {
    final target = Duration(milliseconds: (v * _duration.inMilliseconds).round());
    if (_justAudioSupported) {
      _player?.seek(target);
    } else {
      _playStartOffset = target;
      setState(() => _position = target);
      if (_playing) _desktopPlay();
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return SizedBox(
      width: 240,
      child: Row(
        children: [
          IconButton(
            icon: Icon(_playing ? Icons.pause_circle_filled : Icons.play_circle_filled, size: 36),
            color: colorScheme.primary,
            onPressed: _onPlayPause,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 3,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                    overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                  ),
                  child: Slider(
                    value: _duration.inMilliseconds > 0
                        ? (_position.inMilliseconds / _duration.inMilliseconds).clamp(0.0, 1.0)
                        : 0,
                    onChanged: _onSeek,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(_fmt(_position), style: TextStyle(fontSize: 10, color: colorScheme.outline)),
                      Text(_fmt(_duration), style: TextStyle(fontSize: 10, color: colorScheme.outline)),
                    ],
                  ),
                ),
                if (!widget.isVoice && widget.filename != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Text(widget.filename!, style: TextStyle(fontSize: 10, color: colorScheme.outline),
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ── S362: attachments are stored encrypted, reading goes via the loopback ──
//
// `Image.file`, `VideoPlayerController.file`, `just_audio.setFilePath`,
// `ffprobe` and `ffplay` got the path of a PLAIN-TEXT file until S362.
// The attachment now lies framed and encrypted (`<path>.cmenc`); none
// of these tools learns to read that. But all take an HTTP source,
// and `MediaVault` decrypts frame by frame on `127.0.0.1` — the
// plain text never reaches the disk.
//
// `null` means "not displayable" and leads at the caller to the
// existing substitute display (thumbnail, placeholder) — exactly the
// branch that already exists for the not-yet-downloaded attachment.
String? _mediaUrl(String? plainPath, [String? mimeType]) => plainPath == null
    ? null
    : MediaVault.instance.urlFor(plainPath, mimeType: mimeType);

/// Is the attachment present — encrypted or (still) in plain text?
bool _mediaThere(String? plainPath) =>
    plainPath != null && MediaStore.instance.existsEitherWay(plainPath);

/// Which edit action a message offers, as its i18n key — `null` for none.
///
/// A media message stores its filename as `text` and the bubble never shows
/// that text; only a text that differs from the filename is a caption the
/// user wrote. §21.5.1 edits text only (`MESSAGE_EDITED`), so a media message
/// offers "edit caption" and nothing without a caption (owner decision
/// 08.10.2026, V-EDIT-MEDIA B). Ownership and the edit window are checked by
/// the caller.
@visibleForTesting
String? editLabelKeyFor(UiMessage m) {
  // §17.2: a missed call is no text the user wrote — its text is a key.
  if (m.type == UiMessageType.callMissed) return null;
  if (!m.isMedia) return 'edit';
  final hasCaption = m.text.trim().isNotEmpty && m.text != m.filename;
  return hasCaption ? 'edit_caption' : null;
}

/// A message bubble with its reaction chips, reachable for widget tests.
@visibleForTesting
Widget reactionBubbleForTesting(UiMessage message,
        {String? ownIdHex,
        bool reactionsOffered = true,
        void Function(String action, UiMessage message)? onMessageAction}) =>
    _MessageBubble(
        message: message,
        ownIdHex: ownIdHex,
        reactionsOffered: reactionsOffered,
        onMessageAction: onMessageAction);

/// A message bubble with its translation switch (§21.7a), reachable for
/// widget tests.
@visibleForTesting
Widget translationBubbleForTesting(UiMessage message,
        {MessageTranslationView? translation,
        bool isTranslating = false,
        void Function(String action, UiMessage message)? onMessageAction}) =>
    _MessageBubble(
        message: message,
        translation: translation,
        isTranslating: isTranslating,
        onMessageAction: onMessageAction);

/// The programs `record_linux` runs for a voice recording on Linux
/// (package `record_linux` 1.3.0, constants `_parecordBin` and
/// `_ffmpegBin`), each with the Debian/Ubuntu package that brings it.
const Map<String, String> kLinuxRecorderPrograms = {
  'parecord': 'pulseaudio-utils',
  'ffmpeg': 'ffmpeg',
};

/// The package that brings [program]; the program name itself when it is
/// not one of [kLinuxRecorderPrograms].
String linuxRecorderPackageOf(String program) =>
    kLinuxRecorderPrograms[program] ?? program;

/// Which of [kLinuxRecorderPrograms] no directory of [pathVariable] holds —
/// the same lookup `Process.start` does for a bare program name.
List<String> missingLinuxRecorderPrograms(
    String pathVariable, bool Function(String path) exists) {
  final dirs = pathVariable.split(':').where((d) => d.isNotEmpty).toList();
  return [
    for (final program in kLinuxRecorderPrograms.keys)
      if (!dirs.any((d) => exists('$d/$program'))) program,
  ];
}

/// §21.5.1: "an edited message visibly carries the suffix "(edited)" with
/// the timestamp of the last change" — S410 B1-2: the plain-text bubble
/// showed no mark at all, the inline bubble the time of the original.
String _editedSuffix(AppLocale locale, DateTime editedAt) {
  final local = editedAt.toLocal();
  final hh = local.hour.toString().padLeft(2, '0');
  final mm = local.minute.toString().padLeft(2, '0');
  return '(${locale.get('edited')} $hh:$mm)';
}

/// The full-screen viewer, reachable for widget tests.
@visibleForTesting
Widget messageBubbleForTesting(UiMessage message,
        {BrowserOpenMode browserOpenMode = BrowserOpenMode.normal}) =>
    _MessageBubble(message: message, browserOpenMode: browserOpenMode);

@visibleForTesting
Widget imageViewerForTesting(
        {String? filePath,
        Uint8List? imageBytes,
        String? filename,
        bool forwardingAllowed = true}) =>
    _ImageViewer(
        filePath: filePath,
        imageBytes: imageBytes,
        filename: filename,
        forwardingAllowed: forwardingAllowed);

// ── Image Fullscreen Viewer ──────────────────────────────────────
class _ImageViewer extends StatelessWidget {
  final String? filePath;
  final Uint8List? imageBytes;
  final String? filename;

  /// §23.10: the viewer belongs to its conversation; where forwarding is
  /// off there, the screenshot button refuses here as well.
  final bool forwardingAllowed;
  const _ImageViewer(
      {this.filePath,
      this.imageBytes,
      this.filename,
      this.forwardingAllowed = true});

  @override
  Widget build(BuildContext context) {
    const broken = Icon(Icons.broken_image, size: 96, color: Colors.white54);
    // The thumbnail is the fallback whenever the original cannot be shown
    // (S407-IOS-BILD): a reader that does not answer must not end in the
    // placeholder while a picture of the image is at hand.
    final Widget fallback = imageBytes != null
        ? Image.memory(imageBytes!, errorBuilder: (_, _, _) => broken)
        : broken;
    Widget imageChild;
    final url = _mediaUrl(filePath);
    if (url != null) {
      imageChild = Image.network(
        url,
        errorBuilder: (_, _, _) => fallback,
      );
    } else {
      imageChild = fallback;
    }

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        title: Text(filename ?? '', style: const TextStyle(fontSize: 14)),
        actions: [AppScreenshotButton(forwardingAllowed: forwardingAllowed)],
      ),
      body: Center(
        child: InteractiveViewer(
          minScale: 0.5,
          maxScale: 5.0,
          child: imageChild,
        ),
      ),
    );
  }
}

class _MessageBubble extends StatefulWidget {
  final UiMessage message;
  final bool isEditing;
  final bool isGroup;
  final String senderDisplayName;
  final ChatConfig? chatConfig;
  final void Function(String action, UiMessage message)? onMessageAction;
  final bool isSearchHighlight;
  final BrowserOpenMode browserOpenMode;

  /// §15.7: the counterpart deleted their own identity — the conversation
  /// is an archive, not a chat. Suppresses reply/react/edit/delete/resend
  /// in the actions menu; copy/save/share/forward-out are read/export and
  /// stay available on purpose.
  final bool readOnlyArchive;

  /// §16.3: `false` in a public channel — no "react" entry, and the
  /// reaction chips are not tappable (S459 KS-3).
  final bool reactionsOffered;

  /// The own user id, to mark and toggle the own reaction chip.
  final String? ownIdHex;

  /// §21.7a: the translation switched on at this post, or `null` — the
  /// original is shown (owner S457 E-17: a switch per post).
  final MessageTranslationView? translation;

  /// A "translate" for this post is running.
  final bool isTranslating;

  const _MessageBubble({
    required this.message,
    this.ownIdHex,
    this.translation,
    this.isTranslating = false,
    this.isEditing = false,
    this.isGroup = false,
    this.senderDisplayName = '',
    this.chatConfig,
    this.onMessageAction,
    this.isSearchHighlight = false,
    this.browserOpenMode = BrowserOpenMode.normal,
    this.readOnlyArchive = false,
    this.reactionsOffered = true,
  });

  @override
  State<_MessageBubble> createState() => _MessageBubbleState();
}

class _MessageBubbleState extends State<_MessageBubble> {
  final List<TapGestureRecognizer> _urlRecognizers = [];

  @override
  void dispose() {
    for (final r in _urlRecognizers) {
      r.dispose();
    }
    super.dispose();
  }

  UiMessage get message => widget.message;
  bool get isEditing => widget.isEditing;
  bool get isGroup => widget.isGroup;
  String get senderDisplayName => widget.senderDisplayName;
  ChatConfig? get chatConfig => widget.chatConfig;
  void Function(String action, UiMessage message)? get onMessageAction => widget.onMessageAction;
  bool get isSearchHighlight => widget.isSearchHighlight;
  BrowserOpenMode get browserOpenMode => widget.browserOpenMode;
  bool get readOnlyArchive => widget.readOnlyArchive;

  /// The colour of this bubble's own text — one source for the message text
  /// and every caption drawn inside the bubble (the transcript), so a dark
  /// bubble (photo skin, own accent) never carries dark text.
  /// Captions inside the bubble (transcript, file name and size, forwarded
  /// note, quoted text, neutral status ticks): the bubble text colour at this
  /// alpha. 0.85 keeps WCAG AA 4.5:1 on every solid skin bubble (measured
  /// minimum 5.09:1, own bubble of `teal`); 0.7 fell to 3.61:1 there.
  static const double _captionAlpha = 0.85;

  /// On a photo skin's frosted-glass bubble the caption is the one 85%-white
  /// colour of all secondary text on such surfaces ([kPhotoSecondaryText]).
  Color _captionColor(BuildContext context) {
    final photo = Theme.of(context).character.surfaceRenderMode ==
        SurfaceRenderMode.photo;
    if (photo && !isSearchHighlight && !isEditing) return kPhotoSecondaryText;
    return _bubbleTextColor(context).withValues(alpha: _captionAlpha);
  }

  Color _bubbleTextColor(BuildContext context) {
    final theme = Theme.of(context);
    final useBlur =
        theme.character.surfaceRenderMode == SurfaceRenderMode.photo;
    if (useBlur && !isSearchHighlight && !isEditing) return Colors.white;
    return message.isOutgoing
        ? theme.colorScheme.onPrimaryContainer
        : theme.colorScheme.onSurface;
  }

  /// Default edit window (§21.5.1): the sender's 15 minutes, the same value
  /// the service uses.
  static const _defaultEditWindowMs = kSenderEditWindowMs;

  // §15.7: `readOnlyArchive` closes every action below that would write
  // into (or send from) the conversation. `_canForward`, `_canSaveMedia`
  // and `_canCopyText` are deliberately NOT gated here — reading and
  // exporting stay available on a deleted contact's archive.
  String get _editLabelKey => editLabelKeyFor(message) ?? 'edit';

  bool get _canEdit {
    if (readOnlyArchive) return false;
    if (!message.isOutgoing) return false;
    if (editLabelKeyFor(message) == null) return false;
    final editWindowMs = chatConfig?.editWindowMs ?? _defaultEditWindowMs;
    if (editWindowMs == 0) return false; // editing disabled
    final ageMs = DateTime.now().millisecondsSinceEpoch - message.timestamp.millisecondsSinceEpoch;
    return ageMs <= editWindowMs;
  }

  bool get _canDelete => !readOnlyArchive && message.isOutgoing;

  /// §17.2: a missed call carries an i18n key, not a text — it is neither
  /// forwarded, copied nor sent again as one.
  bool get _isMissedCall => message.type == UiMessageType.callMissed;

  bool get _canForward =>
      !_isMissedCall && (chatConfig?.allowForwarding ?? true);

  bool get _canSaveMedia => message.isMedia &&
      message.filePath != null && !_localCopyLost &&
      (chatConfig?.allowDownloads ?? true);

  /// "Copy to clipboard" on a medium: only where it puts the medium on the
  /// clipboard — Linux every medium, Windows images (S436, S414-12 2b).
  bool get _canCopyMedia =>
      _canSaveMedia && ClipboardHelper.canCopyMedia(message.mimeType);

  /// S399 O-1: a received file whose local copy is gone (not archived —
  /// the archive tile covers that, §21.6).
  bool get _localCopyLost =>
      _archivedMedium() == null &&
      mediaLocalCopyLost(message, (p) => _mediaThere(p));

  bool get _canCopyText => !_isMissedCall && message.text.isNotEmpty;

  bool get _canReply => !readOnlyArchive;

  bool get _canReact => !readOnlyArchive && widget.reactionsOffered;

  /// §12.2: "retry" is the ONLY user action of the state table,
  /// and it stands at exactly one state — `failed`.
  ///
  /// Until S390 it stood at `expired`, i.e. at a state that a clock set
  /// after 14 days (§9.3 forbids the clock). At `failed` it means
  /// what it says: no rung of the ladder has carried.
  /// §15.7: closed in the read-only archive — resending is sending.
  /// A file is never sent again (§9.3, §12.2 "retry — not for a file",
  /// D-34, S398-W1): the action exists for text only.
  bool get _canResend =>
      !readOnlyArchive &&
      message.isOutgoing &&
      !message.isMedia &&
      !_isMissedCall &&
      // The own poll card takes the state of its post (S459 KS-2); the
      // service sends text posts again only (`_resendFailedLegs`).
      message.pollId == null &&
      message.status == MessageStatus.failed &&
      // A group or channel post: only when a member's leg failed — that
      // leg is what goes again (owner decision 30.10.2026, S410 "B").
      (message.fanoutLegs.isEmpty || message.legFailedBy.isNotEmpty);

  /// §21.7a, D-64: only an incoming text post is translated — never what
  /// the user writes, never a medium's name or a missed call's key.
  bool get _canTranslate => canTranslateMessage(message);

  /// The menu entry of the switch per post (owner S457 E-17).
  String get _translateAction =>
      widget.translation != null ? 'show_original' : 'translate';
  String get _translateLabelKey => widget.translation != null
      ? 'translate_show_original'
      : 'translate_post';

  bool get _hasMenu => _canEdit || _canDelete || _canForward || _canSaveMedia || _canCopyText || _canReply || _canReact || _canResend || _canTranslate;

  void _showMessageActions(BuildContext context) {
    if (!_hasMenu) return;
    final locale = AppLocale.read(context);
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetCtx) {
        return SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              if (_canReply)
                ListTile(
                  leading: const Icon(Icons.reply),
                  title: Text(locale.get('reply')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('reply', message); },
                ),
              if (_canReact)
                ListTile(
                  leading: const Icon(Icons.add_reaction_outlined),
                  title: Text(locale.get('react')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('react', message); },
                ),
              if (_canTranslate)
                ListTile(
                  key: const Key('message_action_translate'),
                  leading: const Icon(Icons.translate),
                  title: Text(locale.get(_translateLabelKey)),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call(_translateAction, message); },
                ),
              if (_canCopyText)
                ListTile(
                  leading: const Icon(Icons.copy),
                  title: Text(locale.get('copy_text')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('copy_text', message); },
                ),
              if (_canSaveMedia && !Platform.isIOS)
                ListTile(
                  leading: const Icon(Icons.save_alt),
                  title: Text(locale.get('save_file')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('save_media', message); },
                ),
              if (_canSaveMedia && (Platform.isIOS || Platform.isAndroid || Platform.isMacOS))
                ListTile(
                  leading: const Icon(Icons.share),
                  title: Text(locale.get('share')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('share_media', message); },
                ),
              if (_canCopyMedia)
                ListTile(
                  leading: const Icon(Icons.copy_all),
                  title: Text(locale.get('copy_to_clipboard')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('copy_media', message); },
                ),
              if (_canForward)
                ListTile(
                  leading: const Icon(Icons.forward),
                  title: Text(locale.get('forward')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('forward', message); },
                ),
              if (_canEdit)
                ListTile(
                  leading: const Icon(Icons.edit),
                  title: Text(locale.get(_editLabelKey)),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('edit', message); },
                ),
              if (_canDelete)
                ListTile(
                  leading: const Icon(Icons.delete),
                  title: Text(locale.get('delete')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('delete', message); },
                ),
              // §5.8: Resend action for expired messages
              if (_canResend)
                ListTile(
                  leading: const Icon(Icons.refresh),
                  title: Text(locale.get('msg_resend')),
                  onTap: () { Navigator.pop(sheetCtx); onMessageAction?.call('resend', message); },
                ),
            ],
          ),
        );
      },
    );
  }

  static Skin _getActiveSkin() {
    final activeId = IdentityManager().getActiveIdentity();
    return Skins.byId(activeId?.skinId);
  }

  static double _activeSkinRadius(BuildContext context) => _getActiveSkin().borderRadius;
  static double _activeSkinBorderWidth(BuildContext context) => _getActiveSkin().borderWidth;
  static double _activeSkinElevation(BuildContext context) => _getActiveSkin().shadowElevation;

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final isOutgoing = message.isOutgoing;
    final colorScheme = Theme.of(context).colorScheme;

    // System messages (e.g., member left)
    if (message.senderNodeIdHex.isEmpty) {
      final notice = Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(
            systemNoticeText(locale, message.text),
            style: TextStyle(
              fontSize: 12,
              color: colorScheme.outline,
              fontStyle: FontStyle.italic,
            ),
          ),
        ),
      );
      // §18.1.7: "The interactive event card in the group chat offers: RSVP
      // buttons directly on the card". A received group invitation is an
      // entry without a person (`handleCalendarInvite` writes it with an
      // empty sender), so this early return used to swallow it before the
      // `calendarEventId` branch below was ever reached: the member saw the
      // italic line and no card, no "accept" (S410, gui-49 49.25). The card
      // hangs on the INVITATION only — an UPDATE line stays a notice, because
      // the card above it reads the event live and so updates in place
      // ("in-place update via the same eventId"). Entries already stored
      // carry type and event id, so they show the card too.
      if (message.type == UiMessageType.calendarInvite &&
          message.calendarEventId != null) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            notice,
            ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: MediaQuery.of(context).size.width * 0.75,
              ),
              child: _buildCalendarEventCardContent(context),
            ),
          ],
        );
      }
      return notice;
    }

    // Simple plain-text messages: delegate to the design-system MessageBubble.
    // Complex message types (media, polls, link preview, forwarded,
    // search-highlight, edit mode, group sender label) retain the inline
    // implementation below because MessageBubble only handles plain text.
    // A text with a link is NOT simple (S410, 9.16): MessageBubble draws plain
    // `Text`, so a link in a 1:1 text without a preview card was not
    // tappable at all since d5fc4017 — `_buildTextWithLinks` below makes it
    // a link that opens by the chosen BrowserOpenMode.
    // §21.7a: a post shown translated (or being translated) carries a
    // caption under its text — the inline bubble below draws it.
    final isSimpleText = !message.isMedia &&
        widget.translation == null &&
        !widget.isTranslating &&
        message.pollId == null &&
        !message.hasLinkPreview &&
        !_urlRegex.hasMatch(message.text) &&
        message.forwardedFrom == null &&
        !isEditing &&
        !isSearchHighlight &&
        !(isGroup && !isOutgoing && senderDisplayName.isNotEmpty);
    if (isSimpleText) {
      final ts = df.formatBubbleTime(message.timestamp, locale);
      final String? ticks = isOutgoing ? MessageBubble.statusTicksFor(message.status) : null;
      return MessageBubble(
        text: messageShownText(locale, message),
        isOwn: isOutgoing,
        timestamp: ts,
        statusTicks: ticks,
        replyTo: message.replyToText,
        // MessageBubble takes the emojis only; which ones show is decided by
        // the counts (§16.2.4: totals in a private channel).
        reactions: message.reactionCounts(widget.ownIdHex ?? '').keys.toList(),
        ownReactions: {
          for (final e in message.reactions.entries)
            if (widget.ownIdHex != null && e.value.contains(widget.ownIdHex)) e.key,
        },
        onReactionTap: !_canReact || onMessageAction == null
            ? null
            : (e) => onMessageAction?.call('$kReactionChipAction$e', message),
        // gui-42: surface an active per-chat disappearing-message timer. Uses
        // the accepted/active config (conv.config) — a pending proposal lives
        // separately in conv.pendingConfigProposal and must NOT light this up.
        // §21.5.3: the message's own deadline decides, not the one the
        // conversation has now; a row without a recorded one takes that.
        expiryActive: message.expiryMs != null
            ? message.expiryMs! > 0
            : chatConfig?.expiryDurationMs != null,
        membershipMismatch: message.membershipMismatch,
        editedLabel: message.editedAt == null
            ? null
            : _editedSuffix(locale, message.editedAt!),
        onActionsPressed: _hasMenu
            ? () => _showMessageActions(context)
            : null,
      );
    }

    // #U4 follow-up: keep media/reply/forwarded/edit bubbles transparent so
    // the photo-skin hero asset shows through. Mirror the chat_list_tile /
    // contact_tile chrome (50% black neutral fill + 15% white hairline)
    // so home-screen tiles and chat bubbles render the same frosted-glass
    // language. The previous fix tinted the bubble with the full primary-
    // container color at 78% alpha, which was opaque enough to collapse the
    // BackdropFilter blur visually into a single flat color — exactly the
    // regression the user reported. Outgoing now blends a low-alpha accent
    // tint over the neutral dark so sender vs partner stays distinguishable
    // while the blur remains clearly visible.
    final useBlur = Theme.of(context).character.surfaceRenderMode == SurfaceRenderMode.photo;
    final bubbleRadius = BorderRadius.circular(_activeSkinRadius(context));
    final character = Theme.of(context).character;
    final Color partnerPhotoFill = const Color(0x80000000); // rgba(0,0,0,0.5)
    final Color ownPhotoFill = Color.alphaBlend(
      character.accentColor.withValues(alpha: 0.45),
      const Color(0x80000000),
    );
    final baseColor = isSearchHighlight
        ? colorScheme.tertiaryContainer
        : isEditing
            ? colorScheme.primaryContainer.withValues(alpha: 0.6)
            : isOutgoing
                ? colorScheme.primaryContainer
                : colorScheme.surfaceContainerHighest;
    final bubbleColor = useBlur && !isSearchHighlight && !isEditing
        ? (isOutgoing ? ownPhotoFill : partnerPhotoFill)
        : baseColor;

    Widget bubble = Container(
        margin: const EdgeInsets.symmetric(vertical: 2),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.75,
        ),
        decoration: BoxDecoration(
          color: bubbleColor,
          borderRadius: useBlur ? null : bubbleRadius,
          border: isSearchHighlight
              ? Border.all(color: colorScheme.tertiary, width: 2)
              : isEditing
                  ? Border.all(color: colorScheme.primary, width: 1.5)
                  : useBlur
                      ? Border.all(color: const Color(0x26FFFFFF), width: 1) // 15% white, matches chat_list_tile
                      : _activeSkinBorderWidth(context) > 0
                          ? Border.all(color: colorScheme.outline.withValues(alpha: 0.3), width: _activeSkinBorderWidth(context))
                          : null,
          boxShadow: !useBlur && _activeSkinElevation(context) > 0
              ? [BoxShadow(color: colorScheme.shadow.withValues(alpha: 0.1), blurRadius: _activeSkinElevation(context) * 2, offset: Offset(0, _activeSkinElevation(context)))]
              : null,
        ),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (message.forwardedFrom != null)
                Text(
                  locale.tr('forwarded_from', {'name': message.forwardedFrom!}),
                  style: TextStyle(fontSize: 11, fontStyle: FontStyle.italic, color: _captionColor(context)),
                ),
              if (message.replyToText != null)
                Container(
                  margin: const EdgeInsets.only(bottom: 4),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    border: Border(left: BorderSide(color: colorScheme.secondary, width: 2)),
                    color: colorScheme.secondaryContainer.withValues(alpha: 0.2),
                    borderRadius: const BorderRadius.only(topRight: Radius.circular(4), bottomRight: Radius.circular(4)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (message.replyToSender != null && message.replyToSender!.isNotEmpty)
                        Text(message.replyToSender!, style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: colorScheme.secondary)),
                      Text(
                        message.replyToText!,
                        style: TextStyle(fontSize: 11, color: _captionColor(context)),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              if (isGroup && !isOutgoing && senderDisplayName.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    senderDisplayName,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: colorScheme.primary,
                    ),
                  ),
                ),
              if (message.isMedia) ...[
                _buildMediaContent(context),
                // §22.5.1 (S398-W4): the running lane 2/3 transfer as
                // progress BESIDE the delivery state, never instead of it.
                // Draws nothing while no transfer runs for this message,
                // nothing for a failed file (S436 D-1-A) and nothing for a
                // file the recipient holds complete (S437 N-10).
                TransferProgressLine(
                  messageId: message.id,
                  translate: locale.get,
                  ended: transferLineEnded(message),
                ),
              ]
              else if (message.pollId != null)
                PollCard(pollId: message.pollId!)
              else if (message.calendarEventId != null)
                _buildCalendarEventCardContent(context)
              else ...[
                _buildTextWithLinks(
                  // §21.7a: the switch per post — the translation while it
                  // is on, the original otherwise.
                  widget.translation?.text ?? message.text,
                  TextStyle(
                    // Photo-skin bubble fill is dark (50%-black neutral ±
                    // accent tint): white text + drop shadow there.
                    color: _bubbleTextColor(context),
                    shadows: useBlur && !isSearchHighlight && !isEditing
                        ? const [
                            Shadow(color: Color(0x99000000), blurRadius: 4, offset: Offset(0, 1)),
                          ]
                        : null,
                    // Latin fonts FIRST so digits + ASCII land in a real text
                    // font; Emoji fonts AT THE END so they only kick in when
                    // the previous fonts have no glyph (real emoji codepoints).
                    // 'Roboto' alone wasn't enough — when Skia can't find it,
                    // it falls straight to the fallback list, picking the very
                    // first entry. That used to be Noto Color Emoji, which
                    // contains keycap-emoji glyphs for ASCII digits, hence the
                    // wide spacing.
                    fontFamily: 'Roboto',
                    fontFamilyFallback: const [
                      'Noto Sans',
                      'DejaVu Sans',
                      'Liberation Sans',
                      'Segoe UI',
                      'Helvetica',
                      'Arial',
                      'Noto Color Emoji',
                      'Segoe UI Emoji',
                      'Apple Color Emoji',
                    ],
                  ),
                  context,
                ),
                if (widget.isTranslating)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                          strokeWidth: 1.5, color: _captionColor(context)),
                    ),
                  )
                else if (widget.translation != null)
                  Padding(
                    key: const Key('translation_caption'),
                    padding: const EdgeInsets.only(top: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.translate,
                            size: 12, color: _captionColor(context)),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            locale.tr('translate_badge', {
                              'lang': translationLanguageLabel(
                                  widget.translation!.sourceLanguage),
                            }),
                            style: TextStyle(
                                fontSize: 10,
                                fontStyle: FontStyle.italic,
                                color: _captionColor(context)),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (message.hasLinkPreview)
                  _buildLinkPreviewCard(context),
                if (ChannelUri.findInText(message.text) != null)
                  _buildChannelInviteCard(context),
              ],
              if (message.membershipMismatch)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.warning_amber_rounded, size: 12,
                          color: Colors.orange.shade300),
                      const SizedBox(width: 3),
                      Flexible(
                        child: Text(
                          locale.get('group_membership_mismatch'),
                          style: TextStyle(
                            color: Colors.orange.shade300,
                            fontSize: 10,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              if (message.reactionCounts(widget.ownIdHex ?? '').isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Wrap(
                    spacing: 4,
                    runSpacing: 2,
                    // Emoji and count only, never a name (§16.2.4).
                    children: message
                        .reactionCounts(widget.ownIdHex ?? '')
                        .entries
                        .map((entry) {
                      final mine = widget.ownIdHex != null &&
                          (message.reactions[entry.key]
                                  ?.contains(widget.ownIdHex) ??
                              false);
                      final chip = Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: mine
                              ? colorScheme.primaryContainer
                              : colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
                          border: mine
                              ? Border.all(color: colorScheme.primary, width: 1)
                              : null,
                        ),
                        child: Text(
                          '${entry.key} ${entry.value}',
                          style: const TextStyle(fontSize: 12),
                        ),
                      );
                      if (!_canReact || onMessageAction == null) {
                        return chip;
                      }
                      return InkWell(
                        key: ValueKey('reaction_chip_${entry.key}'),
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => onMessageAction?.call(
                            '$kReactionChipAction${entry.key}', message),
                        child: chip,
                      );
                    }).toList(),
                  ),
                ),
              // §12.2 "warning mark and its reason", §9.4 "Reasons" (S398-W1):
              // a failed file says why — at the sender and the recipient alike.
              if (_failureText(context) case final why?)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.error_outline, size: 14, color: colorScheme.error),
                      const SizedBox(width: 4),
                      Flexible(
                        child: Text(
                          why,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: colorScheme.error,
                                fontSize: 11,
                              ),
                        ),
                      ),
                    ],
                  ),
                ),
              // S437 N-10: a received file that failed after the one request
              // made by itself — each tap asks the sender exactly once more.
              if (!isOutgoing &&
                  message.requestAgain &&
                  mediaFileFailed(message))
                _requestAgainButton(context),
              const SizedBox(height: 2),
              Align(
                alignment: Alignment.centerRight,
                child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (message.editedAt != null) ...[
                    Text(
                      _editedSuffix(locale, message.editedAt!),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: _captionColor(context),
                            fontSize: 10,
                            fontStyle: FontStyle.italic,
                          ),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Text(
                    df.formatBubbleTime(message.timestamp, locale),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: _captionColor(context),
                          fontSize: 10,
                        ),
                  ),
                  if (isOutgoing) ...[
                    const SizedBox(width: 4),
                    // M8: a missing tick is NOT a failed
                    // delivery. In high-secure mode the tick depends on
                    // the SENDER's harvest cadence — it can lag more than an
                    // hour behind a message that the
                    // recipient has long since read. Therefore the
                    // hint says "confirmation pending" instead of "not
                    // delivered", and the colour stays neutral.
                    // The mark is also named to accessibility services with
                    // the same symbol the plain text bubble shows
                    // (`MessageBubble.statusTicksFor`): the icon alone told a
                    // screen reader nothing, and the tooltip is empty once
                    // delivered (S418, AVM 19.A01).
                    Semantics(
                      label: MessageBubble.statusTicksFor(message.status),
                      child: Tooltip(
                        message: _statusTooltip(context, message.status),
                        child: Icon(
                          _statusIcon(message.status),
                          size: 14,
                          color: _statusColor(
                              message.status,
                              message.readByRecipient,
                              colorScheme,
                              _captionColor(context)),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              ),
            ],
          ),
              if (_hasMenu)
                Positioned(
                  top: -8,
                  right: -8,
                  child: PopupMenuButton<String>(
                    padding: EdgeInsets.zero,
                    iconSize: 16,
                    icon: Icon(Icons.more_vert, size: 16, color: _captionColor(context)),
                    onSelected: (action) => onMessageAction?.call(action, message),
                    itemBuilder: (_) => [
                      if (_canReply)
                        PopupMenuItem(value: 'reply', child: Row(children: [const Icon(Icons.reply, size: 18), const SizedBox(width: 8), Text(locale.get('reply'))])),
                      if (_canReact)
                        PopupMenuItem(value: 'react', child: Row(children: [const Icon(Icons.add_reaction_outlined, size: 18), const SizedBox(width: 8), Text(locale.get('react'))])),
                      if (_canTranslate)
                        PopupMenuItem(value: _translateAction, child: Row(children: [const Icon(Icons.translate, size: 18), const SizedBox(width: 8), Text(locale.get(_translateLabelKey))])),
                      if (_canCopyText)
                        PopupMenuItem(value: 'copy_text', child: Row(children: [const Icon(Icons.copy, size: 18), const SizedBox(width: 8), Text(locale.get('copy_text'))])),
                      if (_canSaveMedia && !Platform.isIOS)
                        PopupMenuItem(value: 'save_media', child: Row(children: [const Icon(Icons.save_alt, size: 18), const SizedBox(width: 8), Text(locale.get('save_file'))])),
                      if (_canSaveMedia && (Platform.isIOS || Platform.isAndroid || Platform.isMacOS))
                        PopupMenuItem(value: 'share_media', child: Row(children: [const Icon(Icons.share, size: 18), const SizedBox(width: 8), Text(locale.get('share'))])),
                      if (_canCopyMedia)
                        PopupMenuItem(value: 'copy_media', child: Row(children: [const Icon(Icons.copy_all, size: 18), const SizedBox(width: 8), Text(locale.get('copy_to_clipboard'))])),
                      if (_canForward)
                        PopupMenuItem(value: 'forward', child: Row(children: [const Icon(Icons.forward, size: 18), const SizedBox(width: 8), Text(locale.get('forward'))])),
                      if (_canEdit)
                        PopupMenuItem(value: 'edit', child: Row(children: [const Icon(Icons.edit, size: 18), const SizedBox(width: 8), Text(locale.get(_editLabelKey))])),
                      if (_canDelete)
                        PopupMenuItem(value: 'delete', child: Row(children: [const Icon(Icons.delete, size: 18), const SizedBox(width: 8), Text(locale.get('delete'))])),
                      // §5.8
                      if (_canResend)
                        PopupMenuItem(value: 'resend', child: Row(children: [const Icon(Icons.refresh, size: 18), const SizedBox(width: 8), Text(locale.get('msg_resend'))])),
                    ],
                  ),
                ),
          ],
        ),
    );

    if (useBlur) {
      bubble = ClipRRect(
        borderRadius: bubbleRadius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: bubble,
        ),
      );
    }

    return Align(
      alignment: isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: bubble,
    );
  }

  // ── URL detection and clickable links ──────────────────────────
  static final _urlRegex = RegExp(
    r'https?://[^\s<>\[\]{}|\\^`"]+',
    caseSensitive: false,
  );

  Widget _buildTextWithLinks(String text, TextStyle style, BuildContext context) {
    final matches = _urlRegex.allMatches(text).toList();
    if (matches.isEmpty) return SelectableText(text, style: style);

    for (final r in _urlRecognizers) {
      r.dispose();
    }
    _urlRecognizers.clear();

    final spans = <InlineSpan>[];
    int lastEnd = 0;
    for (final match in matches) {
      if (match.start > lastEnd) {
        spans.add(TextSpan(text: text.substring(lastEnd, match.start)));
      }
      final url = match.group(0)!;
      final recognizer = TapGestureRecognizer()..onTap = () => _openUrl(context, url);
      _urlRecognizers.add(recognizer);
      spans.add(TextSpan(
        text: url,
        style: style.copyWith(
          color: Colors.blue,
          decoration: TextDecoration.underline,
        ),
        recognizer: recognizer,
      ));
      lastEnd = match.end;
    }
    if (lastEnd < text.length) {
      spans.add(TextSpan(text: text.substring(lastEnd)));
    }

    return Text.rich(TextSpan(style: style, children: spans));
  }

  // ── Link Preview Card ─────────────────────────────────────────────────

  /// Height of the link preview image in logical pixels. Fixed, so the card
  /// has its final height in the first frame, before the image is decoded.
  static const double _linkPreviewThumbnailHeight = 150;

  /// S411 (run 6): the base64 text the cached provider was made from, and
  /// the provider itself. `MemoryImage` compares its bytes by identity, so
  /// decoding the base64 again on every build produced a new image cache key
  /// and a new asynchronous decode each time. The provider lives as long as
  /// this bubble's state and is rebuilt only when the thumbnail text changes;
  /// no global cache, so nothing to clean up when a message is deleted.
  String? _linkPreviewThumbnailSource;
  MemoryImage? _linkPreviewThumbnailImage;

  MemoryImage? _linkPreviewThumbnail() {
    final source = message.linkPreviewThumbnailBase64;
    if (source != _linkPreviewThumbnailSource) {
      _linkPreviewThumbnailSource = source;
      final bytes = _safeBase64Decode(source);
      _linkPreviewThumbnailImage = bytes == null ? null : MemoryImage(bytes);
    }
    return _linkPreviewThumbnailImage;
  }

  Widget _buildLinkPreviewCard(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final url = message.linkPreviewUrl!;
    final domain = Uri.tryParse(url)?.host ?? url;

    return GestureDetector(
      onTap: () => _openUrl(context, url),
      child: Container(
        margin: const EdgeInsets.only(top: 6),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest.withAlpha(128),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: colorScheme.outlineVariant.withAlpha(100)),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Thumbnail
            // S411 (run 6): fixed height and a stable image provider. With
            // only a max height and a fresh byte array on every build, the
            // image laid out at height 0 until each new asynchronous decode
            // finished and then grew the bubble by up to 150 lp, after the
            // jump to the bottom had already run, so the newest messages slid
            // under the input row.
            if (_linkPreviewThumbnail() case final thumb?)
              SizedBox(
                height: _linkPreviewThumbnailHeight,
                width: double.infinity,
                child: Image(
                  image: thumb,
                  fit: BoxFit.cover,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Site name
                  if (message.linkPreviewSiteName != null &&
                      message.linkPreviewSiteName!.isNotEmpty)
                    Text(
                      message.linkPreviewSiteName!,
                      style: TextStyle(
                        fontSize: 11,
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w500,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  // Title
                  if (message.linkPreviewTitle != null)
                    Text(
                      message.linkPreviewTitle!,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: colorScheme.onSurface,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  // Description
                  if (message.linkPreviewDescription != null &&
                      message.linkPreviewDescription!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        message.linkPreviewDescription!,
                        style: TextStyle(
                          fontSize: 12,
                          color: colorScheme.onSurfaceVariant,
                        ),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  // Domain
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      domain,
                      style: TextStyle(
                        fontSize: 10,
                        color: colorScheme.outline,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Channel Invite Card ────────────────────────────────────────────────

  Widget _buildChannelInviteCard(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final locale = AppLocale.read(context);
    final channelUri = ChannelUri.findInText(message.text);
    if (channelUri == null) return const SizedBox.shrink();

    final service = context.read<CleonaAppState>().service;
    final alreadyMember = service != null &&
        (service.channels.containsKey(channelUri.channelIdHex) ||
         service.conversations.containsKey(channelUri.channelIdHex));

    return Container(
      margin: const EdgeInsets.only(top: 6),
      decoration: BoxDecoration(
        color: colorScheme.primaryContainer.withAlpha(80),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: colorScheme.primary.withAlpha(60)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(children: [
          Icon(Icons.campaign, size: 28, color: colorScheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  channelUri.name.isNotEmpty ? channelUri.name : locale.get('channel'),
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 14,
                    color: colorScheme.onSurface,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  locale.get('channel'),
                  style: TextStyle(fontSize: 11, color: colorScheme.outline),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (alreadyMember)
            Icon(Icons.check_circle, color: colorScheme.primary, size: 22)
          else
            FilledButton.tonal(
              onPressed: () => _joinChannelFromCard(context, channelUri),
              child: Text(locale.get('channel_join'), style: const TextStyle(fontSize: 12)),
            ),
        ]),
      ),
    );
  }

  void _joinChannelFromCard(BuildContext context, ChannelUri channelUri) {
    final locale = AppLocale.read(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final service = context.read<CleonaAppState>().service;
    if (service == null) return;

    showDialog(
      context: context,
      builder: (d) => AlertDialog(
        title: Row(children: [
          const Icon(Icons.campaign, size: 24),
          const SizedBox(width: 8),
          Expanded(child: Text(
            channelUri.name.isNotEmpty ? channelUri.name : locale.get('channel'),
            overflow: TextOverflow.ellipsis,
          )),
        ]),
        content: Text(locale.get('join_channel_question')
            .replaceAll('{name}', channelUri.name.isNotEmpty ? channelUri.name : channelUri.channelIdHex.substring(0, 16))),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(d),
            child: Text(locale.get('cancel')),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(d);
              final ok = await service.joinPublicChannel(channelUri.channelIdHex);
              if (ok) {
                messenger?.showSnackBar(SnackBar(
                  content: Text(locale.get('channel_joined_success')),
                ));
              } else {
                messenger?.showSnackBar(SnackBar(
                  content: Text(locale.get('channel_not_found')),
                ));
              }
            },
            child: Text(locale.get('channel_join')),
          ),
        ],
      ),
    );
  }

  // ── URL Opening with Incognito Support ────────────────────────────────

  void _openUrl(BuildContext context, String url) {
    switch (browserOpenMode) {
      case BrowserOpenMode.normal:
        launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
      case BrowserOpenMode.incognitoPreferred:
        _launchIncognito(url);
      case BrowserOpenMode.alwaysAsk:
        _showBrowserModeDialog(context, url);
    }
  }

  /// Opens [url] in a private window where this platform can, otherwise
  /// normally — exactly ONE launch either way.
  ///
  /// S410: here stood a loop that started `xdg-open` FIRST (never private)
  /// and then read `stdout` of the detached process, which a detached
  /// process does not have (Dart SDK `_internal/vm/bin/process_patch.dart`
  /// `get stdout`: `throw StateError("stdio is not connected")`) — the read
  /// threw, the loop went on and started the next browser too. On Android it launched normally and then a second time.
  ///
  /// Linux: the default browser's own private switch
  /// ([linuxPrivateBrowserCommands]); a browser without a known switch, or
  /// one whose command is missing, opens normally. Android, iOS, Windows,
  /// macOS: `url_launcher` has no private mode, so the link opens normally.
  Future<void> _launchIncognito(String url) async {
    if (Platform.isLinux) {
      var entry = '';
      try {
        final r = await Process.run('xdg-settings', ['get', 'default-web-browser']);
        if (r.exitCode == 0) entry = (r.stdout as String).trim();
      } catch (_) {/* no xdg-settings: open normally below */}
      for (final cmd in linuxPrivateBrowserCommands(entry, url)) {
        try {
          await Process.start(cmd.first, cmd.sublist(1),
              mode: ProcessStartMode.detached);
          return;
        } on ProcessException {
          continue; // this browser command is not installed
        }
      }
    }
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  void _showBrowserModeDialog(BuildContext context, String url) {
    final locale = AppLocale.read(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(locale.get('open_link')),
        content: Text(Uri.tryParse(url)?.host ?? url),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
            },
            child: Text(locale.get('cancel')),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              _launchIncognito(url);
            },
            child: Text(locale.get('open_link_incognito')),
          ),
          FilledButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
            },
            child: Text(locale.get('open_link_normal')),
          ),
        ],
      ),
    );
  }

  // ── Calendar Event Card (S367 3.6) ───────────────────────────────────────
  // Mirrors the `message.pollId != null` branch above: CALENDAR_INVITE/
  // -UPDATE set `calendarEventId` on the chat message (calendar_protocol_
  // service.dart), this looks the event up live in calendarManager — same
  // lookup-by-id pattern as PollCard, just without its own StatelessWidget
  // because CalendarEventCard takes a resolved CalendarEvent, not an id.
  Widget _buildCalendarEventCardContent(BuildContext context) {
    final locale = AppLocale.read(context);
    final appState = context.watch<CleonaAppState>();
    final service = appState.service;
    if (service == null) return const SizedBox.shrink();
    final event = service.calendarManager.events[message.calendarEventId];
    if (event == null) {
      return Padding(
        padding: const EdgeInsets.all(8),
        child: Text(locale.get('calendar_event_unavailable'),
            style: TextStyle(fontStyle: FontStyle.italic, color: _captionColor(context))),
      );
    }
    return CalendarEventCard(event: event, showCategory: true);
  }

  /// The archived medium, or `null` when this message must be drawn normally.
  ///
  /// The rule itself is [archivedMediumFor] — it lives beside the tile so that
  /// the probe measures the decision the app makes rather than a copy of it.
  /// `_medienDa` is the same presence check the three replaced branches use,
  /// so the tile takes over exactly where they used to fire and nowhere else.
  ArchivePlaceholderInfo? _archivedMedium() => archivedMediumFor(
        message,
        localFilePresent: _mediaThere(message.filePath),
        retrievals: ArchiveRetrievalState.instance,
        previews: ArchivePreviewCache.instance,
      );

  /// Media content for one bubble.
  ///
  /// ── Archived medium (§21.6, S392/C2) ──────────────────────────────────
  ///
  /// The archive branch stands FIRST and it REPLACES, for an offloaded
  /// medium, the three "not downloaded yet" fallbacks in
  /// [_buildPlainMediaContent] — the image thumbnail fallback, the grey video
  /// box and the audio row. Each of them makes a statement that is wrong
  /// about an archived file; see the header of `archive_placeholder_tile.dart`
  /// and `S392-BAU-PLATZHALTER.md` §2.2. They stay for the case they were
  /// written for — a media announcement that was never accepted — and for
  /// that case [_archivedMedium] is null.
  ///
  /// `AnimatedBuilder` and not `setState`: a retrieval changes the state of
  /// ONE message inside a list, and the holder is the thing that knows which.
  /// The holder is re-read INSIDE the builder, so the progress ring follows
  /// the events without the bubble owning any of that state.
  Widget _buildMediaContent(BuildContext context) {
    if (_archivedMedium() == null) return _buildPlainMediaContent(context);
    final locale = AppLocale.read(context);
    return AnimatedBuilder(
      // The preview of tier 2 arrives after the first drawing (S407-VORSCHAU).
      animation: Listenable.merge(
          [ArchiveRetrievalState.instance, ArchivePreviewCache.instance]),
      builder: (context, _) {
        final info = _archivedMedium();
        // A retrieval that succeeded puts the file back, and the tile's whole
        // reason to exist is gone: draw the medium.
        if (info == null) return _buildPlainMediaContent(context);
        final tile = ArchivePlaceholderTile(
          info: info,
          translate: locale.tr,
          // Null while no command path is installed — then the tile is not
          // tappable at all rather than a button that swallows taps. See
          // `ArchiveRetrievalState.sender`.
          onRetrieve: ArchiveRetrievalState.instance.canRequest
              ? () => onMessageAction?.call('archive_retrieve', message)
              : null,
        );
        // The transcript belongs to the MESSAGE, not to the audio file
        // (§21.7) — offloading the recording must not take the words with it.
        // Both audio branches in [_buildPlainMediaContent] show it, so the
        // tile that replaces them has to as well.
        final transcript = message.transcriptText;
        if (transcript == null || transcript.isEmpty) return tile;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            tile,
            Padding(
              padding: const EdgeInsets.only(top: 4, left: 4, right: 4),
              child: Text(
                transcript,
                style: TextStyle(
                    fontSize: 13,
                    color: _captionColor(context)),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildPlainMediaContent(BuildContext context) {
    final locale = AppLocale.read(context);
    final colorScheme = Theme.of(context).colorScheme;

    // S399 O-1: received and completed, but the local copy is gone — say so,
    // instead of a fallback that reads "not downloaded yet". The transcript
    // belongs to the message (§21.7) and stays.
    if (_localCopyLost) {
      final transcript = message.transcriptText;
      final tile = MediaMissingTile(message: message, translate: locale.get);
      if (transcript == null || transcript.isEmpty) return tile;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          tile,
          Padding(
            padding: const EdgeInsets.only(top: 4, left: 4, right: 4),
            child: Text(
              transcript,
              style: TextStyle(
                  fontSize: 13,
                  color: _captionColor(context)),
            ),
          ),
        ],
      );
    }

    // Image with thumbnail or file preview
    if (message.isImage) {
      Widget? imageWidget;

      // Show actual file if downloaded
      final imageUrl = _mediaUrl(message.filePath);
      if (imageUrl != null) {
        imageWidget = ClipRRect(
          borderRadius: BorderRadius.circular(8),
          // iOS field test S121 (flicker while scrolling): gaplessPlayback
          // keeps the old frame during the re-decode; cacheWidth
          // limits the decode to display size (200lp × 3dpr) instead of
          // decoding the full image anew on every rebuild.
          child: Image.network(
            imageUrl,
            width: 200,
            cacheWidth: 600,
            gaplessPlayback: true,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => const Icon(Icons.broken_image, size: 48),
          ),
        );
      } else if (_safeBase64Decode(message.thumbnailBase64) case final tb?) {
        // The SENDER's transmission thumbnail — "you have not downloaded the
        // original", nothing more. S392/C2: an ARCHIVED image never reaches
        // this line any more; `_buildMediaContent` sends it to
        // [ArchivePlaceholderTile] first, because here it said nothing about
        // the share, the date, the size, or how to get the file back
        // (`S392-BAU-PLATZHALTER.md` §2.2).
        // Show thumbnail
        imageWidget = ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Image.memory(
            tb,
            width: 200,
            gaplessPlayback: true,
            fit: BoxFit.cover,
            errorBuilder: (_, _, _) => const Icon(Icons.image, size: 48),
          ),
        );
      }

      // Wrap image with GestureDetector for fullscreen viewer
      if (imageWidget != null) {
        final hasFile = _mediaThere(message.filePath);
        final thumbBytes = _safeBase64Decode(message.thumbnailBase64);
        if (hasFile || thumbBytes != null) {
          imageWidget = GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () async {
              // A user action, not a clock: check once that the reader still
              // answers before the viewer asks it (S407-IOS-BILD).
              await MediaVault.instance.ensureRunning();
              if (!context.mounted) return;
              unawaited(Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => _ImageViewer(
                  filePath: hasFile ? message.filePath : null,
                  imageBytes: thumbBytes,
                  filename: message.filename,
                  forwardingAllowed: _canForward,
                )),
              ));
            },
            child: imageWidget,
          );
        }
      }

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ?imageWidget,
          if (imageWidget == null)
            Container(
              width: 200,
              height: 100,
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Center(child: Icon(Icons.image, size: 48)),
            ),
          if (message.mediaState == MediaDownloadState.announced)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: _downloadButton(context),
            ),
          const SizedBox(height: 2),
          Text(
            message.filename ?? locale.get('image_fallback'),
            style: TextStyle(fontSize: 11, color: _captionColor(context)),
          ),
        ],
      );
    }

    // Video player
    if (message.isVideo) {
      if (_mediaThere(message.filePath)) {
        return _VideoPlayerWidget(
            filePath: message.filePath!, mimeType: message.mimeType);
      }
      // Not yet downloaded.
      //
      // S392/C2: an ARCHIVED video no longer lands here. This grey box with a
      // camera icon is the claim "this was never downloaded", and about a file
      // the archive moved to the share that is simply false — the file WAS
      // here. `_buildMediaContent` draws the tile instead. Video also never
      // carries a still: S392/B1 refuses a frame grab outright
      // (`videoNoFrameGrab`), so the tile is the metadata one.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 240, height: 135,
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Center(child: Icon(Icons.videocam, size: 48)),
          ),
          if (message.mediaState == MediaDownloadState.announced)
            _downloadButton(context),
          Text(message.filename ?? locale.get('video_fallback'),
              style: TextStyle(fontSize: 11, color: _captionColor(context))),
        ],
      );
    }

    // Audio player
    if (message.isAudio) {
      if (_mediaThere(message.filePath)) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            _AudioPlayerWidget(
              filePath: message.filePath!,
              isVoice: message.isVoiceMessage,
              filename: message.filename,
              mimeType: message.mimeType,
            ),
            if (message.transcriptText != null && message.transcriptText!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4, left: 4, right: 4),
                child: Text(
                  message.transcriptText!,
                  style: TextStyle(fontSize: 13, color: _captionColor(context)),
                ),
              ),
          ],
        );
      }
      // Audio not yet downloaded or file missing — show transcript if
      // available. S392/C2: "file missing" no longer covers the archived
      // case; it reaches [ArchivePlaceholderTile] through
      // `_buildMediaContent`. What stays here is the announcement that was
      // never accepted — and the transcript, which belongs to the message and
      // not to the file, so it must survive an offload.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(message.isVoiceMessage ? Icons.mic : Icons.audiotrack, size: 32, color: colorScheme.primary),
              const SizedBox(width: 8),
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(message.filename ?? locale.get('audio_fallback'),
                    style: TextStyle(fontWeight: FontWeight.w500, color: _bubbleTextColor(context))),
                Text(_formatSize(message.fileSize ?? 0), style: TextStyle(fontSize: 11, color: _captionColor(context))),
                if (message.mediaState == MediaDownloadState.announced) _downloadButton(context),
              ]),
            ],
          ),
          if (message.transcriptText != null && message.transcriptText!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4, left: 4, right: 4),
              child: Text(
                message.transcriptText!,
                style: TextStyle(fontSize: 13, color: _captionColor(context)),
              ),
            ),
        ],
      );
    }

    // Non-image file
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          _fileIcon(message.mimeType ?? ''),
          size: 32,
          color: colorScheme.primary,
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                message.filename ?? locale.get('file_fallback'),
                style: TextStyle(fontWeight: FontWeight.w500, color: _bubbleTextColor(context)),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                _formatSize(message.fileSize ?? 0),
                style: TextStyle(fontSize: 11, color: _captionColor(context)),
              ),
              if (message.mediaState == MediaDownloadState.announced)
                _downloadButton(context),
            ],
          ),
        ),
      ],
    );
  }

  Widget _downloadButton(BuildContext context) {
    final locale = AppLocale.read(context);
    return TextButton.icon(
      onPressed: () {
        // Trigger download via the message action callback
        onMessageAction?.call('download', message);
      },
      icon: const Icon(Icons.download, size: 16),
      label: Text(locale.tr('download_button', {'size': _formatSize(message.fileSize ?? 0)})),
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        textStyle: const TextStyle(fontSize: 12),
      ),
    );
  }

  /// S437 N-10: "request again" under a received file that failed after
  /// its automatic request. The tap takes the path of the download button
  /// (`acceptMediaDownload`), which sends exactly one request.
  Widget _requestAgainButton(BuildContext context) {
    final locale = AppLocale.read(context);
    return TextButton.icon(
      key: ValueKey('request-again-${message.id}'),
      onPressed: () => onMessageAction?.call('download', message),
      icon: const Icon(Icons.refresh, size: 16),
      label: Text(locale.get('media_request_again')),
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        textStyle: const TextStyle(fontSize: 12),
      ),
    );
  }

  IconData _fileIcon(String mimeType) {
    if (mimeType.startsWith('audio/')) return Icons.audiotrack;
    if (mimeType.startsWith('video/')) return Icons.videocam;
    if (mimeType == 'application/pdf') return Icons.picture_as_pdf;
    // Specific Office formats BEFORE the generic 'document' check
    if (mimeType.contains('sheet') || mimeType.contains('excel')) return Icons.table_chart;
    if (mimeType.contains('presentation') || mimeType.contains('powerpoint')) return Icons.slideshow;
    if (mimeType.contains('word') || mimeType == 'application/msword') return Icons.description;
    // Generischer 'document' Fallback (z.B. ODF)
    if (mimeType.contains('document')) return Icons.description;
    if (mimeType.contains('zip') || mimeType.contains('archive') || mimeType.contains('compressed')) return Icons.folder_zip;
    if (mimeType.startsWith('text/')) return Icons.article;
    return Icons.insert_drive_file;
  }

  static String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  /// What the state MEANS, not what it is called.
  ///
  /// As long as no receipt is there, the hint reads "confirmation
  /// pending". A recipient who is offline is not an error (§9.1),
  /// and a user waiting for the second tick should not have to guess
  /// whether something is broken.
  /// The reason of a failed file, translated (§9.4 "Reasons", S398-W1);
  /// `null` when the message is not a failed file with a reason.
  String? _failureText(BuildContext context) {
    final reason = message.failureReason;
    if (reason == null || !mediaFileFailed(message)) return null;
    final locale = AppLocale.read(context);
    var text = locale.get('failure_reason_${reason.wireName}');
    final detail = message.failureDetail;
    if (reason == FailureReason.incomplete && detail != null) {
      final parts = detail.split('/');
      if (parts.length == 2) {
        text = locale
            .get('failure_reason_incomplete_counted')
            .replaceAll('{complete}', parts[0])
            .replaceAll('{stripes}', parts[1]);
      }
    }
    return text;
  }

  String _statusTooltip(BuildContext context, MessageStatus status) {
    final locale = AppLocale.read(context);
    switch (status) {
      case MessageStatus.resting:
      case MessageStatus.inTransit:
        return locale.get('receipt_pending');
      default:
        return '';
    }
  }

  /// §12.2, the four marks — and only these four.
  IconData _statusIcon(MessageStatus status) {
    switch (status) {
      // Waiting mark: created, not yet gone out.
      case MessageStatus.resting:
        return Icons.hourglass_empty;
      // ONE tick: gone out, no receipt. Until S390 it depended on
      // `placed` — a state that mycelium never produced; the user
      // therefore saw the waiting mark until the two ticks came.
      case MessageStatus.inTransit:
        return Icons.check;
      // TWO ticks: the recipient has receipted (§9.2).
      case MessageStatus.delivered:
        return Icons.done_all;
      // Warning mark: no rung has carried.
      case MessageStatus.failed:
        return Icons.error_outline;
    }
  }

  /// **Only `failed` is red** (§12.2: warning mark, and the only state
  /// with a user action).
  ///
  /// A missing receipt is not a failed delivery: the
  /// recipient can be off for a week and the message can rest in the post box
  /// (§9.1 — "A recipient who is offline is not an error"). It then
  /// stands on one tick for a week, neutrally coloured. `failed`
  /// by contrast means "no rung has carried" — that is an error and
  /// may look like one.
  ///
  /// [readByRecipient] colours the two ticks blue. That is the
  /// READ MARK and not a fifth state (§21.5.4, can be switched off per
  /// chat): the mark stays the same, only the colour changes.
  Color? _statusColor(MessageStatus status, bool readByRecipient,
      ColorScheme colorScheme, Color neutral) {
    if (status == MessageStatus.failed) return colorScheme.error;
    if (readByRecipient && status == MessageStatus.delivered) {
      return Colors.blue;
    }
    return neutral;
  }
}

/// Chat background widget.
///
/// Pass-through — the AppBarScaffold now renders SkinSurface fullscreen
/// behind the entire body, so no extra background layer is needed here.
class _ChatBackground extends StatelessWidget {
  final Widget child;
  const _ChatBackground({required this.child});

  @override
  Widget build(BuildContext context) => child;
}
