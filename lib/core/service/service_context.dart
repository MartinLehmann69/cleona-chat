import 'dart:typed_data';
import 'package:cleona/core/crypto/file_encryption.dart';
import 'package:cleona/core/storage/message_store.dart';
import 'package:cleona/core/storage/channel_index.dart';
import 'package:cleona/core/moderation/moderation_config.dart';
import 'package:cleona/core/identity/identity_context.dart';
import 'package:cleona/core/service/harvest_event.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/generated/proto/app_payloads.pb.dart' as proto;
import 'package:cleona/generated/proto/transport.pb.dart' as proto;
import 'package:mycelium/mailbox.dart' show Mailbox;

/// Shared context interface for extracted service modules.
///
/// CleonaService implements this and passes itself to sub-services
/// (ChannelModerationService, PollService, etc.) so they can read
/// shared state and call common operations without circular imports.
abstract class ServiceContext {
  IdentityContext get identity;
  // `CleonaNode get node;` was dropped without replacement on 31.08. (CUT).
  //
  // THERE ARE READERS, and they are all V3. Re-measured over
  // `lib/core/service/`: `channel_moderation_service.dart:444,492,1612`,
  // `poll_service.dart:418,496,516,912,920` and `call_service.dart:172`
  // access via `_ctx.node` exclusively `routingTable`,
  // `sendInfraTo` and `primaryIdentity` — three members that were deleted with
  // `lib/core/node/`. These call sites therefore die
  // anyway; the type edge here just no longer keeps them alive.
  // `calendar_protocol_service.dart` does not read `node` at all.
  //
  // The replacement is NOT `V41Node` at this place: the V4.1 delivery
  // hangs off the service (`attachV41`), not off the context, and `sendToUser`
  // below is the path the sub-services are to take.
  String get profileDir;
  String get displayName;

  Map<String, ContactInfo> get contacts;
  Map<String, Conversation> get conversations;
  Map<String, GroupInfo> get groups;
  Map<String, ChannelInfo> get channels;
  ChannelIndex get channelIndex;

  Future<bool> sendToUser({
    required Uint8List recipientUserId,
    required proto.MessageType messageType,
    required Uint8List payload,
    // S368: here stood `Uint8List? senderUserId` — the
    // override parameter of the send site. Measured with a
    // bracket-balancing counter over `lib/`, `bin/` and `test/`:
    // zero `sendToUser(...)` calls passed it.
    Uint8List? groupId,
    Uint8List? messageId,
    proto.ContentMetadata? contentMetadata,
    proto.EditMetadata? editMetadata,
    proto.ExpiryMetadata? expiryMetadata,
    proto.ErasureCodingMetadata? erasureMetadata,
    List<bool>? l3Result,
    int? groupMembershipEpoch,
    Uint8List? groupMembershipHash,
    // When set, bypasses per-user device resolution/cache and sends only to
    // this specific device (e.g. a DELIVERY_RECEIPT addressed back to the
    // exact device that sent the original frame, not just any known device
    // of that user).
    Uint8List? targetDeviceId,
    // When true, skips Layer 3 offline delivery (S&F + Erasure). Used for
    // ephemeral signaling (call invites) that is useless when delayed.
    bool skipL3 = false,
    // ── THE 31-DAY RETENTION CLASS (§21.1) ──────────────────────────────
    //
    // §22.5.1 specifies at this seam a `TtlClass ttl = TtlClass.standard`
    // ("14 d default, 31 d administrative"). `TtlClass` does not exist in the code
    // (`grep -rn TtlClass lib/` — zero hits, S361); [management]
    // is the minimal equivalent with exactly two values.
    //
    // It is a parameter of the SEND SITE and not a property of the
    // message type: routine and emergency rotation share
    // `MT_KEY_ROTATION_BROADCAST`, and only the second is
    // management class (v4_1 l. 1007-1008 against §4.5.4 "an ordinary
    // delivery"). A classifier over `messageType` would therefore be
    // demonstrably wrong.
    //
    // Effective ONLY on the Secure path — the Speed onion stores nothing
    // that would have a deadline.
    bool management = false,
    // S438 (inventory W3 C8): `outLegs` (a list of [SendLeg] with the
    // V3 `NetworkPacket`) fell — no implementation ever filled it; the
    // last reader went in S357 (`call_manager.dart`).
    // No key overrides (B-3, S398, E6; v4_2 §22.5.1): a co-member who is not
    // a contact is reached as a group pair (§4.3), found by the UserID.
  });

  void saveChannels();

  /// §14.7 Type 22 CHANNEL_JOINED: the identity created, joined or changed
  /// [channel] on this device — its state goes to the other own devices.
  void mirrorChannelToOwnDevices(ChannelInfo channel);
  void saveConversations();

  /// Loads the history of a conversation lazily (S366, stage B).
  ///
  /// After start a conversation carries only its youngest message;
  /// whoever iterates over `conversation.messages` or searches in it calls this
  /// first. Without the call the search finds nothing and reports nothing —
  /// the error would be silent.
  void ensureLoaded(String conversationId);
  void notifyStateChanged();

  Future<bool> publishChannelToIndex(String channelIdHex);

  bool hasChannelPermission(ChannelInfo channel, String action);

  bool get reducedMode;
  ModerationConfig get moderationConfig;
  FileEncryption get fileEnc;

  /// The encrypted store of this identity (§21.4.1).
  ///
  /// It carries messages, conversations and — since the second part of
  /// S366 — the collections that used to have a JSON file each.
  MessageStore get store;

  /// [messageId]: the wire identifier of this leg, when a message of the own
  /// history tracks it (`UiMessage.fanoutLegs`); otherwise one is drawn.
  Future<void> sendEncryptedPayload(
    Uint8List recipientUserId,
    proto.MessageType messageType,
    Uint8List payload, {
    Uint8List? groupId,
    Uint8List? messageId,
  });

  void addMessageToConversation(String conversationId, UiMessage msg,
      {bool isGroup = false, bool isChannel = false});

  /// §16.2.5: serves a post of [groupIdHex] (a poll, a vote …) on the shared
  /// key — once, deposited and nudged. Returns the members still to be
  /// served on pairwise legs, or `null` when the group or channel runs on
  /// pairwise legs here.
  ///
  /// [msg]: the message of the own history this post carries (the own poll
  /// card, S459 KS-2) — it takes the state of the placing (§16.2.3).
  Future<Set<String>?> sharedKeyServe(
      String groupIdHex, proto.MessageType messageType, Uint8List payload,
      {UiMessage? msg});

  /// §9.1, §16.2.3: the legs in `msg.fanoutLegs` were recorded or sent —
  /// indexed for their receipts, the display set to the weakest leg (a post
  /// on the shared key keeps the state of its placing), written to the store.
  void outgoingLegsChanged(UiMessage msg);

  /// §16.2.2 (D-152): the epoch and hash a frame into [entityIdHex] carries
  /// (fields 18/19), so that a member that does not see the sender's role
  /// yet waits for it.
  ({int? epoch, Uint8List? hash}) roleRoster(String entityIdHex);

  /// §16.2.2 (D-152): the authority gate refused [event] for
  /// [entityIdHex] — it waits when it names a newer epoch than this device
  /// holds, and is discarded otherwise.
  void roleRefused(String entityIdHex, HarvestEvent event);

  /// §16.2.1, §18.4.3: whether an anonymous poll can be built in the group
  /// or channel [entityIdHex] — only on pairwise legs.
  bool anonymousPollPossible(String entityIdHex);

  /// §16.2.2: whether this identity may post into the group [entityIdHex] —
  /// `false` for a member of a group in announcement mode.
  bool mayPostInGroup(String entityIdHex);

  /// §16.2.4/§16.2.5: whether votes in [entityIdHex] go 1:1 to the poll's
  /// creator, who publishes the tally — a private channel, and a group in
  /// announcement mode on the shared key.
  bool tallyAtCreator(String entityIdHex);

  /// §16.2.5 "Mixed operation within 4.2": the capability bits [hex] showed
  /// in its last notice (0: none received).
  int capabilitiesOf(String hex);

  /// The capability bits this identity shows.
  int get ownCapabilities;

  /// The mycelium mailbox of this identity (§18.4.2 vote box), `null` while
  /// none is attached.
  Mailbox? get myceliumMailbox;
}
