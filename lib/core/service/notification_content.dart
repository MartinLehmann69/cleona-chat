/// What a system notification shows (§22.8 "What a system notification
/// shows", "A notification without content"; D-49, D-123 items 8 and 9).
///
/// ── THE SETTING ───────────────────────────────────────────────────────────
///
/// "A notification without content": one setting, device-wide and off by
/// default. It lies where the master mute lies — one row of
/// `DeviceStore.areaSettings` in `device.db` (§4.5.2 "device-wide
/// settings"), the same for every identity of the device.
///
/// With it on, every message notification shows only that a message arrived,
/// every invitation to a group or channel only that an invitation arrived,
/// and every reminder only that a reminder is due: the title is the product
/// name, the text one existing key (`notification_new_message`,
/// `invitation_label`, `notification_reminder_due`). A missed call is an
/// ordinary message (D-45) and is reduced with it. The ringing of a call is
/// not handed to this module at all (`CallService`, its own platform way)
/// and keeps the caller's name, as §22.8 says.
///
/// ── THE WORDS ─────────────────────────────────────────────────────────────
///
/// Every text is formed in Dart from `translations.dart` in the language of
/// the user interface (§24.1: no platform resource files). The iOS background
/// fetch hands the finished titles and texts to Swift, which only shows them.
///
/// Nothing here runs on a timer, nothing is sent, nothing is logged.
library;

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/service/notification_sound_service.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/storage/device_store.dart';

/// The key of the row in `DeviceStore.areaSettings`.
const String kNotificationWithoutContentSettingKey =
    'notification_without_content';

/// Reads the setting; no database or no row means off (the default, D-49).
bool notificationWithoutContentRead(DeviceStore? store) {
  try {
    final row = store?.entry(
        DeviceStore.areaSettings, kNotificationWithoutContentSettingKey);
    return row?['on'] == true;
  } on Object {
    return false;
  }
}

/// Stores the setting. Returns false when there is no database to write to
/// (no master seed yet).
bool notificationWithoutContentWrite(DeviceStore? store, bool on) {
  if (store == null) return false;
  store.putEntry(DeviceStore.areaSettings,
      kNotificationWithoutContentSettingKey, {'on': on});
  return true;
}

/// The kinds of notification the setting reduces. The ringing of a call is
/// deliberately not one of them (§22.8 "A call keeps showing the caller's
/// name"). A reaction to one of the user's own messages is reduced to the
/// fact that a message arrived (S437 E-4 K-2, as Signal-Android and
/// -Desktop do: "New message").
enum NotificationKind { message, invitation, reminder, reaction }

/// The name a notification without content carries as its title — the same
/// product name the desktop notifiers register (`service_daemon.dart`).
String notificationProductName([NetworkChannel? channel]) =>
    (channel ?? activeNetworkChannel) == NetworkChannel.beta
        ? 'Cleona Beta'
        : 'Cleona Chat';

/// The title and text handed to the platform's notification service.
///
/// [title] and [body] are what the notification shows without the setting;
/// with [withoutContent] both are replaced, and nothing of them remains.
({String title, String body}) notificationShown({
  required NotificationKind kind,
  required String title,
  required String body,
  required bool withoutContent,
  required String Function(String key) words,
  String? productName,
}) {
  if (!withoutContent) return (title: title, body: body);
  final key = switch (kind) {
    NotificationKind.message => 'notification_new_message',
    NotificationKind.invitation => 'invitation_label',
    NotificationKind.reminder => 'notification_reminder_due',
    NotificationKind.reaction => 'notification_new_message',
  };
  return (title: productName ?? notificationProductName(), body: words(key));
}

// ── A REACTION (S437 E-4, Signal's form; S436-F1-REAKTION-WIE-SIGNAL.md) ──
//
// A contact's or member's reaction to one of the user's own messages
// notifies like a message of that conversation. Each conversation has one
// reaction notification of its own beside its message notification, in the
// same group: one line per reaction not yet seen (Android InboxStyle), on iOS
// one notification per reaction stacked with the conversation, on the
// desktop the newest replaces the one before. A reaction counts as no unread
// item and moves no badge.

/// The text of a reaction notification: the reaction and the beginning of
/// the user's own message [own] it concerns — at most 100 characters, for
/// media and files the kind (§22.8 "What a system notification shows",
/// Signal "Reacted 👍 to: \"…\""). Neither the emoji nor the text is logged.
String reactionNotificationText(
    String emoji, UiMessage own, String Function(String key) words) {
  final String what;
  if (own.type == UiMessageType.text || own.type == UiMessageType.channelPost) {
    final runes = own.text.runes;
    what = runes.length > 100
        ? '${String.fromCharCodes(runes.take(100))}...'
        : own.text;
  } else {
    what = mediaNotificationText(own.type, own.mimeType, words);
  }
  return words('notification_reaction_body')
      .replaceAll('{emoji}', emoji)
      .replaceAll('{text}', what);
}

/// One line of a reaction notification: [key] names the person and the
/// message (one reaction per person per message, §21.5.1), so a replaced
/// reaction keeps its line and a removed one leaves it.
class ReactionNotificationLine {
  final String key;
  final String title;
  final String body;
  const ReactionNotificationLine(this.key, this.title, this.body);

  /// The key of the line of [personHex]'s reaction on message [messageId].
  static String keyOf(String messageId, String personHex) =>
      '${messageId}_$personHex';
}

/// What changed in the reaction notification of one conversation, handed to
/// the platform. [lines] is every reaction not yet seen, oldest first; empty
/// means the notification goes. [added] is the key of the line that came or
/// changed now, [removed] the key of the line that left; [cleared] the
/// conversation was opened (here or on another own device, §14.7 Type 5).
/// [alert] whether it rings (false: a line added within L4's 2 s, a removal,
/// a clearing); [bySystem] whether the system notification itself carries
/// the sound (D-125 (1), `notificationSoundBySystem`).
class ReactionNotificationUpdate {
  final String conversationId;
  final List<ReactionNotificationLine> lines;
  final String? added;
  final String? removed;
  final bool cleared;
  final bool alert;
  final bool bySystem;
  const ReactionNotificationUpdate({
    required this.conversationId,
    required this.lines,
    this.added,
    this.removed,
    this.cleared = false,
    this.alert = false,
    this.bySystem = false,
  });

  /// The line [added] names, or null.
  ReactionNotificationLine? get addedLine {
    for (final l in lines) {
      if (l.key == added) return l;
    }
    return null;
  }
}

/// The identifier of a conversation's reaction notification on the desktop,
/// where the newest replaces the one before. Not the conversation's own
/// identifier, so it never replaces the message notification.
String reactionNotificationId(String conversationId) =>
    'reaction:$conversationId';

/// The prefix of every reaction notification on iOS; the rest is the
/// conversation and the line (`BackgroundFetchHandler.swift`).
const String kIosReactionNotificationPrefix = 'cleona_reaction_';

/// The text of a media message's notification: its kind in the words of the
/// interface (§22.8 "for media and files, the kind or the file name in place
/// of the text"). [filename] is shown for a file when given.
String mediaNotificationText(
  UiMessageType type,
  String? mimeType,
  String Function(String key) words, {
  String? filename,
}) {
  switch (type) {
    case UiMessageType.image:
    case UiMessageType.gif:
      return '📷 ${words('image_fallback')}';
    case UiMessageType.video:
      return '🎬 ${words('clipboard_video')}';
    case UiMessageType.voiceMessage:
      return '🎤 ${words('voice_message')}';
    default:
      if (mimeType != null && mimeType.startsWith('audio/')) {
        return '🎵 ${words('clipboard_audio')}';
      }
      if (filename != null && filename.isNotEmpty) return '📎 $filename';
      return '📎 ${words('file_fallback')}';
  }
}

/// The text of the one batch notification of the first collection after a
/// start (§22.8 "Bundling rule", D-124): [count] new messages in
/// [conversations] conversations. The title is the product name. One
/// message keeps the ordinary `notification_new_message`; both batch texts
/// are worded so they hold for every number from 2 upwards (S422
/// translations, D-124).
String firstCollectionBatchText(
    int count, int conversations, String Function(String key) words) {
  if (count <= 1) return words('notification_new_message');
  if (conversations <= 1) {
    return words('notification_batch_one_conversation')
        .replaceAll('{count}', '$count');
  }
  return words('notification_batch_conversations')
      .replaceAll('{count}', '$count')
      .replaceAll('{conversations}', '$conversations');
}

/// The identifier of the batch notification: one for the whole first
/// collection — a later batch (the next start) replaces it. Not a
/// conversation, so reading one conversation leaves it; the badge at 0
/// removes it with every other (Android `updateBadgeCount`, iOS
/// `applyBadge`).
const String kFirstCollectionNotificationId = 'first_collection';

// ── WHO RINGS (§22.8, D-125 (1)) ──────────────────────────────────────────
//
// "On Android and iOS a system notification alone carries sound and
// vibration while the app is in the background; in the foreground only the
// app plays them. On the desktop the notification is silent and Cleona
// plays its own sound (D-116)." Never both ways for one notification. Quiet
// hours, the master mute and L1–L4 have decided before either way is asked
// (`_shouldSuppressNotification`); this decides only WHICH way gives the
// signal.
//
// The one exception, Android with a mixed setting (S422, coordinator's rule
// on D-125): a channel carries sound AND vibration, a notification can only
// be silenced as a whole (`setSilent`), and further channels are not built.
// So with exactly one of sound and vibration off, the notification is silent
// and the app — kept running by the foreground service (§12.6) — gives in
// the background just what is on. Every setting holds, no double signal.

/// The platform as far as notifications go.
enum NotificationPlatform { android, ios, desktop }

/// Who gives sound and vibration for one notification (§22.8, D-125 (1)).
class NotificationSignal {
  /// The app plays its own sound.
  final bool appSound;

  /// The app vibrates itself.
  final bool appVibration;

  /// The system notification carries sound (and with it the platform's
  /// vibration); otherwise it is posted silent.
  final bool system;

  const NotificationSignal(
      {required this.appSound,
      required this.appVibration,
      required this.system});

  @override
  String toString() =>
      'NotificationSignal(appSound: $appSound, appVibration: $appVibration, '
      'system: $system)';
}

/// The rule of §22.8 after L5 (D-125 (1)) for one notification:
/// - desktop: the app, always; the notification is silent (D-116);
/// - Android and iOS in the foreground ([resumed]): the app only;
/// - iOS in the background: the notification only, ringing with the
///   message sound on (the app is suspended there and cannot play);
/// - Android in the background: the notification only when sound AND
///   vibration are on; with one of them off the notification is silent and
///   the app gives what is on (the exception above).
/// "Sound on" is the switch the app's own sound obeys
/// (`playMessageSound`: sound and message sound), "vibration on" the one
/// `vibrate` obeys.
NotificationSignal notificationSignal(NotificationSettings settings,
    {required NotificationPlatform platform, required bool resumed}) {
  final sound = settings.soundEnabled && settings.messageSoundEnabled;
  final vibration = settings.vibrationEnabled;
  if (platform == NotificationPlatform.desktop || resumed) {
    return NotificationSignal(
        appSound: sound, appVibration: vibration, system: false);
  }
  if (platform == NotificationPlatform.ios) {
    return NotificationSignal(
        appSound: false, appVibration: false, system: sound);
  }
  if (sound && vibration) {
    return const NotificationSignal(
        appSound: false, appVibration: false, system: true);
  }
  return NotificationSignal(
      appSound: sound, appVibration: vibration, system: false);
}

/// The sound of a system notification of the iOS app, as a file name in
/// `Library/Sounds` (where `UNNotificationSound(named:)` looks,
/// https://developer.apple.com/documentation/usernotifications/unnotificationsound;
/// copied there at launch, `BackgroundFetchHandler.installNotificationSounds`),
/// or `null` for a silent notification — whenever the system notification
/// does not give the signal ([bySystem], `notificationSoundBySystem`:
/// app in the foreground, or message sound off). [soundName] is the sound
/// chosen for the conversation (`notificationSoundName`, D-125 (1a): it also rings in
/// the notification on iOS); without one the standard message sound. Always
/// the same file the app plays in the foreground (`playMessageSound`), an
/// unknown name included (`Ringtone.fromName`).
String? iosNotificationSoundName(
    {required bool bySystem, String? soundName}) {
  if (!bySystem) return null;
  return NotificationSoundService.iosSoundFile(soundName == null
      ? NotificationSoundService.messageSoundFile
      : Ringtone.fromName(soundName).filename);
}

// Until S422 here stood `FetchedNotification`, `fetchedNotification` and
// `messageNotificationText`: the iOS background fetch formed its own
// notification per conversation for Swift to post. Since D-124 the services
// form and post every notification themselves (`_postSystemNotification`),
// also at the cold start of the wake-up; the native side only sets the badge.
