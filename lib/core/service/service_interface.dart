import 'dart:typed_data';
import 'package:cleona/core/archive/archive_config.dart'
    show ArchiveConfig, ArchiveSettingsView;
import 'package:cleona/core/archive/archive_types.dart'
    show ArchiveRetrievalStart;
import 'package:cleona/core/archive/share_identity.dart'
    show ShareIdentityState;
import 'package:cleona/core/archive/voice_transcription_config.dart'
    show TranscriptionStatus;
export 'package:cleona/core/archive/voice_transcription_config.dart'
    show TranscriptionStatus;
import 'package:cleona/core/channels/system_channels.dart';
import 'package:cleona/core/channels/system_channel_api.dart';
import 'package:cleona/core/translation/translation_types.dart';
export 'package:cleona/core/translation/translation_types.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/stats/network_stats.dart';
import 'package:cleona/core/contact/contact_seed.dart' show ContactSeedBuilder;
import 'package:cleona/core/contact/invite_issue_refusal.dart';
// Re-export COMPLETELY, not `show InviteIssueRefusal`: the
// mapping reason → wire identifier → message lives in an EXTENSION, and
// an extension does not travel via a `show` list of the type. With the
// narrow version `refusal.messageKey` did not translate in the UI.
export 'package:cleona/core/contact/invite_issue_refusal.dart';
import 'package:cleona/core/service/notification_sound_service.dart';
import 'package:cleona/core/media/link_preview_fetcher.dart';
import 'package:cleona/core/calendar/calendar_copy.dart' show PeerFreeBusy;
import 'package:cleona/core/calendar/calendar_manager.dart';
import 'package:cleona/core/polls/poll_manager.dart';
import 'package:cleona/core/identity/identity_context.dart';
import 'package:cleona/core/crypto/hd_wallet.dart' show HdWallet;
import 'package:cleona/core/service/readiness_names.dart';
export 'package:cleona/core/service/readiness_names.dart';
import 'package:cleona/core/service/invitation_card_types.dart';
export 'package:cleona/core/service/invitation_card_types.dart';
import 'package:cleona/core/service/moderation_registration_info.dart'
    show ModerationRegistrationInfo;
export 'package:cleona/core/service/moderation_registration_info.dart'
    show ModerationRegistrationInfo, ModerationRegistrationState;

/// What became of the user's request to rotate the keys (§4.5.4, §14.8).
enum KeyRotationOutcome {
  /// The keys of this device changed.
  rotated,

  /// A co-signing round began; nothing rotates before its quorum.
  waitsForDevices,

  /// Nothing changed and nothing waits.
  notStarted,

  /// No answer that says it (a timeout, a failure on the way): the keys may
  /// have changed, so nothing may be claimed.
  unknown,
}

/// [need]/[have]: the approvals of the round at
/// [KeyRotationOutcome.waitsForDevices], otherwise 0.
typedef KeyRotationResult = ({KeyRotationOutcome outcome, int need, int have});

/// §7.5: what a `ROTATION_APPROVAL_REQUEST` is actually asking the user for.
///
/// Both occasions travel the same wire channel (`TwinSyncType`
/// `ROTATION_APPROVAL_REQUEST`/`_RESPONSE`) and produce the same
/// countersignature format, but they are two different questions to the human:
/// "your identity keys are being replaced" versus "a device is being removed
/// from your identity". Without this discriminator a Linked Device announces
/// every request as an Emergency Key Rotation, so a device-set change would be
/// confirmed under a false description — a genuine signature for something the
/// user was never asked about. Mirrors `proto.ApprovalKind`.
enum RotationApprovalKind {
  /// Emergency Key Rotation. The hash is `computeRotationHash(...)` over the
  /// new User pubkeys.
  keyRotation('key_rotation'),

  /// Device-set change (the §7.5 shrink proof). The hash is
  /// `computeDeviceSetChangeHash(...)` over the REMAINING device node ids and
  /// the sequence number of the manifest that will carry the proof.
  deviceSetChange('device_set_change');

  const RotationApprovalKind(this.wireName);

  /// Stable identifier on the IPC boundary. Deliberately a string and not the
  /// enum index: the IPC payload is JSON and must not silently re-map when a
  /// value is inserted into this enum.
  final String wireName;

  /// Unknown/absent names map to [keyRotation] — the same fallback the proto
  /// default (`APPROVAL_KIND_KEY_ROTATION = 0`) gives for senders that predate
  /// the field, so old and new peers read an unmarked request identically.
  static RotationApprovalKind fromWireName(String? name) =>
      RotationApprovalKind.values.firstWhere(
        (k) => k.wireName == name,
        orElse: () => RotationApprovalKind.keyRotation,
      );
}

/// Abstract interface for the Cleona service.
/// Both CleonaService (direct) and IpcClient (remote) implement this.
/// Whether the daemon on the other end of the IPC boundary mints identities
/// the same way this build does.
///
/// The two halves of the app are separate binaries deployed separately, so
/// they can disagree about the one formula that decides who everybody is
/// (`userId = SHA-256(kIdentityDomain ‖ ed25519_pk ‖ mldsa65_pk)`, v4.2
/// §4.1). When they do, every
/// UserID the daemon reports is a value the GUI cannot reproduce: the GUI
/// then cannot honestly hand out a ContactSeed, because the self-check that
/// makes a seed self-certifying (`ContactSeed.verifyIntegrity`) must fail.
/// Measured 2026-08-30 — see [HdWallet.identityDerivationFingerprint].
enum IdentityDerivationSkew {
  /// Measured equal — the GUI can vouch for what the daemon reports.
  ok,

  /// Not measurable: no snapshot yet, or a daemon older than the fingerprint.
  /// Says nothing about agreement; must not be reported as a defect.
  unknown,

  /// Measured different. Fail closed and say so.
  mismatch;

  /// Classify a fingerprint reported by the other half of the app against the
  /// one this build computes.
  ///
  /// A missing or empty value is [unknown], never [mismatch]: a daemon older
  /// than this field reports nothing, and calling that a defect would raise a
  /// false alarm on every rollout where one half lags by a build. Only a
  /// value that is present AND different is a measured disagreement.
  static IdentityDerivationSkew classify(String? reportedFingerprint) {
    if (reportedFingerprint == null || reportedFingerprint.isEmpty) {
      return IdentityDerivationSkew.unknown;
    }
    return reportedFingerprint == HdWallet.identityDerivationFingerprint
        ? IdentityDerivationSkew.ok
        : IdentityDerivationSkew.mismatch;
  }
}

/// What of an issued invitation goes into the ContactSeed
/// (§15.3, §15.5).
///
/// NOT `InviteRecord`: that is the entry in the issuer's book and
/// carries counter, revocation and label. Only what the seed needs
/// goes over the interface — class, deadline, key. A book record that
/// wandered over IPC would be a second truth next to the book.
///
/// [inviteClassCode] is the ONE-character code from `InviteClass` (`c`, `p`,
/// …) and not the enum value: `service_interface.dart` lives below the
/// UI and is not to pull in `core/contact/`, and over IPC
/// the value has to go through JSON anyway.
class IssuedInvite {
  const IssuedInvite({
    required this.inviteClassCode,
    required this.index,
    required this.inviteKey,
    this.expiresAtMs,
  });

  /// `InviteClass.code` — one character.
  final String inviteClassCode;

  /// Running number in the issuer's book (§15.3.1 `i` in `K_inv(i)`).
  final int index;

  /// `K_inv(i)` — the CARRIER of the contact request (§15.3.2). Without it
  /// the request has no tagline on which the issuer would ever harvest it.
  final Uint8List inviteKey;

  /// Expiry in ms since epoch, `null` for an unlimited invitation.
  final int? expiresAtMs;
}

/// The result of [ICleonaService.issueInviteForSharing]: either the
/// invitation or the REASON why there is none.
///
/// Until S381 the call returned `null` and the reason stayed in the
/// issuer's log — the UI then guessed the most frequent one. Why
/// that is worse than no reason at all is in the header of
/// `invite_issue_refusal.dart`.
typedef InviteIssueResult = InviteIssueOutcome<IssuedInvite>;

/// An open invitation, as the UI has to list it
/// (§15.3.2 cap, §15.3.3 single revocation).
///
/// Deliberately WITHOUT `K_inv(i)`: listing and revoking do not need
/// the key, and what is not needed does not travel
/// across the process boundary either.
class OpenInvitation {
  const OpenInvitation({
    required this.index,
    required this.inviteClassCode,
    required this.expiresAtMs,
    required this.label,
    required this.singleUse,
  });

  /// `i` from `K_inv(i)` (§15.3.1) — the identifier for revocation.
  final int index;

  /// `InviteClass.wireChar` — one character.
  final String inviteClassCode;

  /// Expiry in ms since epoch, `null` for an unlimited invitation.
  final int? expiresAtMs;

  /// Label under which it was issued (e.g. `qr-card`).
  final String label;

  /// §15.4: single-use invitation of the self-acceptance class.
  final bool singleUse;

  Map<String, dynamic> toJson() => {
        'index': index,
        'class': inviteClassCode,
        'expiresAtMs': expiresAtMs,
        'label': label,
        'singleUse': singleUse,
      };

  static OpenInvitation fromJson(Map<String, dynamic> j) => OpenInvitation(
        index: j['index'] as int? ?? 0,
        inviteClassCode: j['class'] as String? ?? '',
        expiresAtMs: j['expiresAtMs'] as int?,
        label: j['label'] as String? ?? '',
        singleUse: j['singleUse'] == true,
      );
}

abstract class ICleonaService {
  // State
  Map<String, Conversation> get conversations;

  // Callbacks for GUI
  void Function()? onStateChanged;
  void Function(String conversationId, UiMessage message)? onNewMessage;
  void Function(String nodeIdHex, String displayName)? onContactRequestReceived;
  void Function(String nodeIdHex)? onContactAccepted;

  // Getters
  String get nodeIdHex;
  /// Profile directory of the ACTIVE identity — in `CleonaService` from the
  /// `ServiceContext` (= `identity.profileDir`), in `IpcClient` from the
  /// daemon's `get_state` snapshot. **Not** `AppPaths.dataDir`:
  /// that is the process sink for lines that belong to no identity.
  ///
  /// Used by GUI-side bridges (e.g. [AndroidCalendarBridge]) that
  /// build their own [CLogger] and whose lines belong in the log of the SAME
  /// identity the daemon also writes to.
  String get profileDir;
  /// §13.3.4: until when the rescue bundle of the ACTIVE identity lies with
  /// its holders (last deposit + 7 d); `null`: no bundle in the network.
  /// In `IpcClient` from the daemon's `get_state` snapshot.
  DateTime? get recoveryBundleValidUntil;
  /// Welle 5/6: Device-Node-ID (≠ User-ID) for direct InfraFrame addressing
  /// before the Auth-Manifest is published. Used by ContactSeed-URI.
  String get deviceNodeIdHex;
  /// Welle 5: Device-X25519-PK (32 bytes) — KEM subject for First-CR.
  /// Embedded in ContactSeed-URI so the receiver skips the 2D-DHT lookup.
  Uint8List get deviceX25519Pk;
  /// Welle 5: Device-ML-KEM-768-PK (1184 bytes) — see [deviceX25519Pk].
  Uint8List get deviceMlKemPk;
  /// rev3: User-Ed25519-PK (32 bytes) — trust-anchor for ContactSeed v2.
  Uint8List get userEd25519Pk;
  /// SR-2 (§8.1.1): founding User-Ed25519-PK — the key whose hash IS the
  /// userId. Equals [userEd25519Pk] for never-rotated identities; the
  /// ContactSeed emits the `fp` field only when the two differ.
  Uint8List get foundingEd25519Pk;
  /// The readiness state (§22.7): `searching` | `connecting` | `ready`.
  ///
  /// **The only quantity that speaks about DELIVERABILITY.** The three
  /// peer counters below count acquaintances; this state counts
  /// evidence — confirmed outbound relays that have accepted a placement.
  /// §22.7: "gates hang off the readiness state `ready`, never off a raw
  /// acquaintance count."
  ///
  /// **§22.7.2, normative for the transfer:** both implementations
  /// of this interface — the in-process service and the IPC client —
  /// deliver the value identically. A field that the daemon keeps and that the
  /// IPC client answers with a constant or a hard-wired `null`
  /// is a defect: the GUI would then show an immovable
  /// readiness, and the observable transition would be lost exactly in the
  /// layer meant to make it visible. The guard
  /// `smoke_ipc_interface_completeness.dart` checks this mechanically.
  ///
  /// As a string, not as an enumeration: the value crosses a
  /// JSON boundary, and `Readiness` lives in `lib/core/tagline/` — the
  /// service interface should not have to import the delivery layer
  /// just to name a state.
  String get readinessState;

  /// §25.4 — confirmed sync partners, separated by direction.
  ///
  /// **Outbound** are the partners this node itself reaches;
  /// they carry the OWN delivery and feed the readiness.
  /// **Inbound** are those that reach it; they say how much this
  /// node contributes for others, and are a precondition for inbound
  /// calls (§17). §28.7 rule 3 demands the separate numbers for displays
  /// — until AP-5 they did not cross the IPC boundary, and every display
  /// above it had to take one of the three V3 peer numbers as a substitute.
  ///
  /// They are EXPLICITLY no statement of deliverability: that is
  /// [readinessState] and only it (§22.7.3 "no display element derives
  /// deliverability from a partner count").
  ///
  /// `null` = this delivery layer has no such number (mycelium, S405 A-2);
  /// a display then leaves the line out instead of showing 0 (§25.2 rule 4).
  int? get syncPartnersOutbound;
  int? get syncPartnersInbound;

  /// §25.4 "Answering neighbours" — the number `ready` hangs on (>= 2).
  ///
  /// Under mycelium the host's answering neighbours (§22.7.1); there is no
  /// independence criterion by network block.
  int get independentSyncPartners;


  /// §24.4.2 — DATA SAVER MODE: whether it is IN EFFECT ("a visible
  /// state, not a setting buried in a submenu").
  bool get dataSaverActive;

  /// §24.4.2 — the setter. **Only a user action calls it**
  /// ("the app may suggest but must never activate it itself").
  ///
  /// Returns [kDataSaverOk] when stored; any other value is a failure
  /// reported back (e.g. no service over IPC), never swallowed.
  String setDataSaver(bool on);

  /// V4.2 §11.9 — whether the fourth neighbour source (external address entries on
  /// public relays) is switched on. A DEVICE value: it applies to
  /// the one node of the device. "The source can be switched off by the
  /// user. A node with it switched off neither reads nor publishes."
  bool get externalRecordsEnabled;

  /// V4.2 §11.9 — the setter, ONLY from a user action. `false` if
  /// no node is attached and therefore nothing was set.
  bool setExternalRecordsEnabled(bool on);

  // ── §12.7: THE OTHER TWO NETWORK SWITCHES (S398-W4) ─────────────────
  //
  // Replaces the S373 consent per segment of the V4.1 layer, whose only
  // writer (`attachV41`) had no caller — the tile always said "no own
  // network" and the 4.2 cover stream never heard of the wish. §12.7 and
  // D-7 ask for plain switches with fixed defaults. Both are DEVICE values
  // (one host, §4.5.1); without a started host the setters report `false`.

  /// §12.7 "fewer empty cover packets on W/LAN" — the stored wish.
  /// Default OFF.
  bool get coverReduceEnabled;

  /// Whether the reduction TAKES EFFECT now: switched on AND on an
  /// unmetered link (§5.1 — on metered data it never applies). The display
  /// shows this, not only the switch position.
  bool get coverReduceActive;

  /// The setter, ONLY from a user action.
  bool setCoverReduce(bool on);

  /// §12.7 "router mapping (§7.3)" — the stored setting. Default ON.
  bool get portMappingEnabled;

  /// The setter, ONLY from a user action. Off lays the mapping and the
  /// pinhole down at once; on asks the router at once.
  Future<bool> setPortMappingEnabled(bool on);

  /// S457 A (E-17 A-F2): the user's consent to be a quiet door on TCP 443
  /// over W/LAN. Default OFF. A phone on the mobile network needs none.
  bool get doorConsentEnabled;

  /// Whether this device listens as a door NOW — the effect, not the wish.
  bool get doorActive;

  /// The setter, ONLY from a user action after the dialog that says router
  /// and firewall must let TCP 443 in.
  Future<bool> setDoorConsent(bool on);

  /// D-176 (1): whether the door is private — its entries go only to the
  /// contacts chosen. Default public. A device value.
  bool get doorPrivateEnabled;

  /// The contacts (UserID hex) of THIS identity that get a private door.
  List<String> get doorPrivateContacts;

  /// The setter, ONLY from a user action: public or private, and this
  /// identity's chosen contacts.
  Future<bool> setDoorPrivate(bool private, List<String> contacts);

  /// S461 (D-176 (2)): the user's consent to be a WebRTC door on a UDP port
  /// of its own. Default OFF; never on a phone.
  bool get webrtcDoorConsentEnabled;

  /// Whether this device listens as a WebRTC door NOW — the effect.
  bool get webrtcDoorActive;

  /// Whether this build carries the WebRTC stack on this platform (M-7).
  bool get webrtcDoorAvailable;

  /// The WebRTC door's own UDP port (0 while unknown) — the dialog names it.
  int get webrtcDoorPort;

  /// The setter, ONLY from a user action after the dialog that says router
  /// and firewall must let that UDP port in.
  Future<bool> setWebrtcDoorConsent(bool on);

  // ── §21.3.3 item 3: THE SIZE OF THE BULK CACHE (S407-MASSENCACHE) ────
  //
  // What this device holds of lane 3 for others (§9.4). A DEVICE value like
  // the switches above; the tiers and defaults stand in
  // `bulk_cache_setting.dart`.

  /// The size of the running bulk cache in MB; without a started host the
  /// platform default of D-32.
  int get bulkCacheMb;

  /// The setter, ONLY from a user action; [mb] must be one of
  /// `kBulkCacheTiersMb`. A smaller size frees the space at once. `false`
  /// without a started host or for a size that is no tier.
  Future<bool> setBulkCacheMb(int mb);

  // ── THREE GETTERS, ONE NUMBER — AND NO RECONCILIATION WITH THE STATS ──
  //
  // Until 01.09.2026 (S360) the constraint "Must match
  // `NetworkStats.activePeerCount` and the Connection Sheet list" stood here.
  // It had been VIOLATED since the CUT of 31.08., and not a
  // little: `peerCount` delivered the V4.1 session partners (a real
  // number different from 0), `NetworkStats.activePeerCount` delivered
  // constantly 0 because its writer had fallen with the routing table.
  // The home screen showed N, the network statistics 0 — the same question,
  // two answers.
  //
  // Resolved by making the RECONCILIATION PARTNER disappear:
  // `activePeerCount` was dropped when the network statistics were cut down to
  // V4.1 quantities. The network statistics now show the
  // direction-separated partner numbers (§25.4) and read them via
  // [syncPartnersOutbound]/[syncPartnersInbound] from THIS
  // interface — i.e. from the same source as everything here. A
  // divergence is thereby no longer possible, instead of merely
  // forbidden.
  //
  // ALL THREE GETTERS DELIVER THE SAME NUMBER, and that is no oversight:
  // V3 distinguished routing table / bidirectionally confirmed / reachable via a
  // live relay. This distinction presupposes a
  // routing table, and that no longer exists (reasoning at
  // `CleonaService._sessionPartnerCount`). Inventing three different numbers
  // would be the worse answer.
  //
  // WHAT IT STANDS FOR IN THE UI: home badge, settings,
  // contacts, connection status, Android foreground notification.
  int get peerCount;
  int get confirmedPeerCount;
  int get reachablePeerCount;
  /// Whether an inbound port mapping is open (§25.9).
  ///
  /// SINCE S373 (07.09.2026) with a producer again: `CleonaService` reads
  /// `PortMapper.hasMapping` (UPnP/IGD + NAT-PMP/PCP,
  /// `lib/core/link_io/`), the IPC path passes the value through
  /// unchanged. Between the CUT (31.08.) and today it was a constant
  /// `false` — the four display sites (chip "UPnP", two
  /// system channel reports, crash and contact report) permanently showed
  /// "no".
  bool get hasPortMapping;
  /// True once at least one peer has been confirmed by a direct packet in
  /// the current daemon session. Used by the QR convergence gate (§8.1.1).
  bool get hasSessionConfirmedPeers;
  /// When the node started — used by the QR convergence indicator.
  DateTime? get nodeStartedAt;
  /// User-initiated NAT-Wizard trigger (e.g. icon-tap). Same effect as the
  /// automatic trigger but bypasses the dismiss-until flag so the user can
  /// always re-open it. GUI's `_natWizardShown` latch is also reset.
  void requestNatWizard();
  int get port;
  Future<bool> setPort(int newPort);
  List<String> get localIps;
  String? get publicIp;
  int? get publicPort;
  bool get isRunning;
  String get displayName;
  /// True when the user clicked "Open anyway (limited)" on the
  /// [UpdateRequiredScreen] splash. While active, all user-message send/edit/
  /// delete paths short-circuit and incoming user messages are silently
  /// dropped. Per-session, not persisted; every restart re-shows the splash.
  /// IpcClient defaults to false (the daemon manages reducedMode locally and
  /// the GUI sets it before IPC handshake — sec-h5 §8.2 / T11).
  bool get reducedMode;

  List<ContactInfo> get acceptedContacts;
  List<ContactInfo> get pendingContacts;
  List<ContactInfo> get pendingOutgoingContacts;

  /// §5.5b / §8.1.1 step 3: outgoing CRs a seed peer has confirmed storing
  /// (`FIRST_CR_STORE_ACK`). Arch:3665 requires the sender to show these as
  /// "zugestellt (gespeichert)". Before S299 the status existed but had no
  /// getter, so the contact vanished from the UI the moment the store
  /// succeeded — success looked exactly like losing the request.
  List<ContactInfo> get storedForDeliveryContacts;
  ContactInfo? getContact(String nodeIdHex);
  List<Conversation> get sortedConversations;

  /// Central, stable CR generator. Network data is computed once when
  /// the mesh converges (peers confirmed + public IP discovered) and
  /// cached. UI screens call [ContactSeedBuilder.getContactSeedFor]
  /// instead of assembling ContactSeeds themselves.
  ContactSeedBuilder get contactSeedBuilder;

  /// Whether this build and the service it talks to derive identities alike.
  /// In-process implementations are the same binary and answer [
  /// IdentityDerivationSkew.ok]; the IPC client measures it.
  IdentityDerivationSkew get identityDerivationSkew;

  // Groups
  Map<String, GroupInfo> get groups;
  /// §16.2.2 (S403, V2): whether this device was REMOVED from the group (or
  /// left channel) of [conversationId] by an owner or an admin. The
  /// conversation stays readable, marked as removed; writing is blocked.
  bool isRemovedFromGroup(String conversationId);

  /// §16.2.1, §18.4.3 (S407 group list): whether an anonymous poll can be
  /// created in the group or channel [conversationId] — not on the shared
  /// key, not from 17 members on. The poll editor disables the switch.
  bool anonymousPollPossible(String conversationId);

  /// §18.4.2 option B (S457): whether a new anonymous poll in the group
  /// [conversationId] gets a vote box — anonymous toward the fellow voters.
  /// Otherwise it runs as option A, anonymous in the result only.
  bool voteBoxPossible(String conversationId);

  /// §16.3, §8.1 (S446 K8a): whether this identity reads the public channel
  /// [channelIdHex] and its last collection found no fixed neighbour to
  /// relay it — the chat says new posts cannot be collected right now.
  bool channelCannotCollect(String channelIdHex);
  Future<String?> createGroup(String name, List<String> memberNodeIdHexList);
  Future<UiMessage?> sendGroupTextMessage(String groupIdHex, String text, {String? replyToMessageId, String? replyToText, String? replyToSender});
  /// [via] names what triggered the leaving (a fixed ASCII tag, not UI
  /// text); it only goes into the log line `Left group` (S415-B3).
  Future<bool> leaveGroup(String groupIdHex, {String via = 'unknown'});
  /// §16.2.2: the answer to the question asked once when the own identity is
  /// the only member left ([GroupInfo.aloneQuestionDue]). [delete] removes
  /// the group as leaving does; otherwise the group is kept and never asked
  /// about again. `false` when no question waits for [groupIdHex].
  Future<bool> answerGroupAloneQuestion(String groupIdHex,
      {required bool delete});
  /// B-3 (v4_2 §16.2.2): joining an invited group is an explicit act of the
  /// user; only then are its group pairs formed ([GroupInfo.joined]).
  Future<bool> joinGroup(String groupIdHex);
  Future<bool> inviteToGroup(String groupIdHex, String memberNodeIdHex);
  Future<bool> removeMemberFromGroup(String groupIdHex, String memberNodeIdHex);
  Future<bool> setMemberRole(String groupIdHex, String memberNodeIdHex, String role);
  void Function(String groupIdHex, String groupName)? onGroupInviteReceived;

  // Channels
  Map<String, ChannelInfo> get channels;
  Future<String?> createChannel(String name, List<String> subscriberNodeIdHexList, {
    bool isPublic = false,
    bool isAdult = true,
    String language = 'de',
    String category = 'general',
    String? description,
    String? pictureBase64,
  });
  Future<UiMessage?> sendChannelPost(String channelIdHex, String text);

  Future<bool> leaveChannel(String channelIdHex);
  Future<bool> inviteToChannel(String channelIdHex, String memberNodeIdHex);
  Future<bool> removeFromChannel(String channelIdHex, String memberNodeIdHex);
  Future<bool> setChannelRole(String channelIdHex, String memberNodeIdHex, String role);
  void Function(String channelIdHex, String channelName)? onChannelInviteReceived;

  // Public channel search & moderation
  Future<List<ChannelIndexEntry>> searchPublicChannels({String? query, String? language, bool? includeAdult});
  Future<bool> publishChannelToIndex(String channelIdHex);
  Future<bool> joinPublicChannel(String channelIdHex);
  /// §16.3, D-148: whether a public channel [name] in [language] may be
  /// created now — `null` when it may, else the reason
  /// (`PublicChannelRefusal.name`: `notRegistered`, `languageMissing`,
  /// `nameInvalid`, `nameTaken`, `unavailable`). A missing language is taken
  /// up into the next registration generation (S444 K7, P41-3).
  Future<String?> publicChannelRefusal(String name, String language);
  /// §16.4 "Reports" — see [ChannelReportOutcome] (S444 K5: signed by the
  /// role pseudonym, fed into the cover stream).
  Future<ChannelReportOutcome> reportChannel(String channelIdHex, int category, List<String> evidencePostIds, {String? description});
  /// §16.4 individual-post report (never CSAM).
  Future<ChannelReportOutcome> reportPost(String channelIdHex, String postId, int category, {String? description});
  List<JuryRequest> get pendingJuryRequests;
  /// The user opened the requests tab — an edge of the moderation channel
  /// (§16.0) — and reads the drawn requests.
  List<JuryRequest> openJuryRequests();
  /// §16.4 "Vote via Linkable Ring Signature": the own vote on the drawn
  /// request [juryId] (case id hex) in [round].
  Future<JuryVoteOutcome> castJuryVote(String juryId, int round, JuryVoteResult choice);
  /// §16.4 "The jury sees exactly: … the evidence posts of the case": the
  /// evidence posts of the drawn request [juryId] in [round], collected
  /// from the channel's keepers when the user opens the request — without
  /// joining, without a conversation; one not handed out any more is
  /// `available: false` (S446 K8c).
  Future<List<JuryEvidencePost>> juryEvidence(String juryId, int round);
  /// §16.6 "posting frequency" of the plausibility jury: the post entries
  /// the channel's keepers list per UTC day of the last 7, oldest first —
  /// nothing fetched; `null` without a held directory entry or an answering
  /// keeper (S446 K8c).
  Future<List<int>?> channelPostingFrequency(String channelIdHex);
  /// §16.4 "The objection": the operator's objection against the first
  /// tombstone verdict of the channel.
  Future<ObjectionOutcome> fileObjection(String channelIdHex);
  /// AP-5a: async because on daemon platforms this crosses the IPC boundary.
  /// A synchronous signature forced `IpcClient` to answer `{}` forever.
  Future<Map<String, dynamic>> getChannelModerationInfo(String channelIdHex);
  Future<bool> dismissPostReport(String channelIdHex, String reportId);
  Future<bool> submitBadgeCorrection(String channelIdHex, {String? newName, String? newDescription});
  Future<bool> contestCsamHide(String channelIdHex);
  void Function(JuryRequest request)? onJuryRequestReceived;
  /// §16.3/§16.5 (B13): this identity's role registration as held on this
  /// device — read only, see `moderation_registration_info.dart`.
  Future<ModerationRegistrationInfo> moderationRegistrationInfo();

  // Call state
  CallInfo? get currentCall;
  void Function(CallInfo call)? onIncomingCall;
  void Function(CallInfo call)? onCallAccepted;
  void Function(CallInfo call, String reason)? onCallRejected;
  void Function(CallInfo call)? onCallEnded;

  /// A 1:1 call did not come about because Plane D carries no media (§17.3).
  /// [reason] is what the UI names, [diagnostic] the untranslated log line.
  void Function(CallUnavailableReason reason, String diagnostic)?
      onCallUnavailable;

  // Actions
  Future<UiMessage?> sendTextMessage(String recipientUserIdHex, String text, {String? replyToMessageId, String? replyToText, String? replyToSender});
  /// Submits a file into a chat.
  ///
  /// NO `secureChoice` ANYMORE (S389). The parameter carried the answer of the
  /// consent dialog — "send in Secure mode" or "switch to Speed for this
  /// file". That is a choice of the send path per transfer,
  /// and §12.1 allows none: "The interface offers no delivery-mode
  /// control." Its only producer was moreover the switch that
  /// fell with the same change.
  ///
  /// What §24.4.5 still demands at this place — a consent
  /// per transfer that does NOT choose between two paths but names the
  /// consequences of ONE — is recorded as finding B-M2 in
  /// `mycelium/berichte/S389-BAU-MODUS.md`.
  ///
  /// [consent] (§9.4 "Consent", §24.4.5): the user has agreed, for THIS file,
  /// that it takes a media lane (2 or 3). Without it a file of 256 KB or
  /// more is not sent and the message ends `failed`; lane 1 needs none.
  Future<UiMessage?> sendMediaMessage(String conversationId, String filePath,
      {bool consent = false});

  /// Progress of a running lane 2 or 3 transfer (§22.5.1 `TransferPhase`):
  /// [percent] 0..100. Beside the delivery state, never instead of it.
  /// The parts count of the same report ([TransferProgress.done] of
  /// [TransferProgress.total]) is [mediaTransferProgressOf] at call time —
  /// recorded before the callback runs (S436 F2).
  void Function(String conversationId, String messageId, TransferPhase phase,
      int percent)? onMediaTransferProgress;

  /// The last progress of [messageId], or `null` if no transfer runs.
  TransferProgress? mediaTransferProgressOf(String messageId);
  Future<bool> acceptMediaDownload(String conversationId, String messageId);
  Future<bool> editMessage(String conversationId, String messageId, String newText);
  Future<bool> deleteMessage(String conversationId, String messageId);

  // `checkExpiredMessages` stood here. Fell with S390: §9.3 —
  // "There is no timer that expires messages and no background retry
  // loop." A message stays `inTransit` until a receipt arrives
  // or the user gives up.

  /// §9.3: resend a given-up message ([MessageStatus.failed])
  /// — the one user action §12.2 offers at all.
  ///
  /// The retry gets a new identifier; the old entry
  /// stays `failed` and is removed from the conversation.
  Future<UiMessage?> resendFailedMessage(String conversationId, String messageId);
  Future<void> sendReaction({required String conversationId, required String messageId, required String emoji, required bool remove});
  Future<bool> updateChatConfig(String conversationId, ChatConfig config);

  /// §16.2.2: the owner or an admin changes the name, the description or
  /// the image of the group or private channel [conversationId]; the change
  /// goes to every member. `null` leaves a field as it is, an empty
  /// [description] removes it, [setPicture] with [pictureBase64] `null`
  /// removes the image. `false` when this identity may not change it, the
  /// name is empty, the description is longer than
  /// [kGroupDescriptionAtMost] characters or the image larger than
  /// [kGroupPictureAtMost] bytes.
  Future<bool> updateGroupProfile(String conversationId,
      {String? name,
      String? description,
      bool setPicture = false,
      String? pictureBase64});
  void updateConversationNotifications(String conversationId, {bool? enabled, String? soundName});
  Future<bool> acceptConfigProposal(String conversationId);
  Future<bool> rejectConfigProposal(String conversationId);
  /// Forwards a message to another conversation. A forwarded file goes out
  /// through [sendMediaMessage]; [consent] is that call's consent (§9.4
  /// "Consent") and means nothing for a text.
  Future<UiMessage?> forwardMessage(String sourceConversationId, String messageId, String targetConversationId,
      {bool consent = false});
  void markConversationRead(String conversationId);

  /// Loads the history of a conversation lazily (S366, stage B).
  ///
  /// After start a conversation carries only its YOUNGEST message —
  /// it is the preview in the list. Whoever displays or
  /// searches the history calls this first; the second call does nothing.
  ///
  /// **In the service the call takes effect immediately** (the store is right beside it),
  /// **in the GUI client it only triggers** — there the history lives at the
  /// other end of a socket, and the UI redraws as soon as
  /// it is there. Whoever definitely needs it takes
  /// `IpcClient.ensureLoadedAsync` on the client.
  void ensureLoaded(String conversationId);

  /// Loads the history of ALL conversations.
  ///
  /// Only for the few operations that really need the whole stock
  /// — the archive run searches by age, the
  /// restore answer carries the history. **Not as a convenient
  /// substitute for [ensureLoaded]:** here the memory peak comes back
  /// against which stage B was built.
  void ensureAllLoaded();
  /// Track which conversation the user is currently viewing in the foreground.
  /// Used to suppress in-app notifications for messages in the active chat.
  /// Pass null when no chat is open.
  void setActiveConversationId(String? conversationId);
  /// Track whether the app is in the foreground (AppLifecycleState.resumed).
  /// Combined with setActiveConversationId to gate notification suppression.
  /// [triggerNodeHarvest] (default `true`): on the edge
  /// "was in the background, is now in front" additionally triggers the catch-up harvest of the
  /// NODE (§22.6, variant C). A caller that calls this method in
  /// a loop over several identities passes `false` and
  /// runs the node part itself exactly once — otherwise the one
  /// node harvests N times for a single event (S376, P5 finding 5).
  /// (The network change had the same separation until S407-LB-P12; there
  /// the one entry `networkChangeEdge` replaced it.)
  void setAppResumed(bool isResumed, {bool triggerNodeHarvest = true});
  void sendTypingIndicator(String conversationId);
  void toggleFavorite(String conversationId);
  Future<bool> setProfilePicture(String? base64Jpeg);
  String? get profilePictureBase64;
  void updateDisplayName(String newName);
  // `sendContactRequest` was dropped (S388-BAU-KONTAKT): on V4.2 the
  // contact request is packet (2) of the first contact in mycelium and is created when
  // redeeming a card ([redeemInvitationText],
  // [redeemInvitationCardBytes], §15.5).

  /// Issues an invitation and returns what a ContactSeed
  /// needs of it: class, deadline and `K_inv(i)` (§15.3, §15.5).
  ///
  /// ── WHY THIS IS ON THE INTERFACE AND NOT ONLY ON THE SERVICE ──
  ///
  /// Until S380 `contact_share_card` called `svc.issueInvitation(...)` on
  /// an `is CleonaService` downcast. That only works **in-process**
  /// (Android/iOS). On every daemon platform — Linux, Windows, macOS —
  /// the UI talks via IPC, the downcast yielded `null`, and
  /// instead of the selection the card showed the sentence "this view is
  /// connected to a background service and shows the code without
  /// invitation".
  ///
  /// **Consequence, measured in the field on 10.09.2026:** the ContactSeed of these
  /// platforms never carried `ki`, and the then `sendContactRequest` rejected
  /// every first request after 9 ms — "the ContactSeed carries no
  /// invitation key `ki` (§15.5) … ki=false". **On the desktop
  /// no first contact was thus possible**, on any path. (S389: the path has been
  /// dropped since S388-BAU-KONTAKT; the first request today comes from
  /// the invitation card, §15.5.)
  ///
  /// ── WHO MAY ISSUE STAYS UNCHANGED (§15.3) ──────────────────────────
  ///
  /// "Invitations can only be issued by the device that holds the
  /// identity." Exactly that still happens: the call is executed IN THE DAEMON.
  /// It holds the master seed (`service_daemon.dart:671`),
  /// it keeps the invitation book, and it is the one that harvests the invitation line
  /// (§15.3.2) — an invitation created in the UI would have
  /// no harvester. The UI is the front part of the same device;
  /// the path there is the same 0600 Unix socket (Windows: TCP +
  /// token) over which seed dialog, messages and contact data already
  /// run. The trust boundary does not move as a result.
  ///
  /// ── THE REASON TRAVELS ALONG (S381, 11.09.2026) ────────────────────
  ///
  /// Until S381 this said: "`null` means: not issued — cap
  /// reached (§15.3.4), book unreadable (§21.4) or no master seed for
  /// this identity (§15.3.1). **The reason is in the issuer's
  /// log.**" Exactly this last sentence was the defect: the
  /// UI cannot read a log, so it GUESSED the most frequent
  /// reason. But §15.3.1 demands that the UI NAMES the consequence.
  ///
  /// The result therefore carries the reason as a value. Reasoning and the
  /// four branches: `invite_issue_refusal.dart`.
  Future<InviteIssueResult> issueInviteForSharing({
    required String inviteClassCode,
    Duration? validity,
    bool singleUse = false,
    String label = 'qr-card',
  });

  /// The open invitations of this identity (§15.3.2).
  ///
  /// Needed because the cap was a dead end: the message
  /// "Revoke one before you create a new one" pointed to a path
  /// that did not exist. Throws if the book is there and unreadable
  /// (§21.4) — an empty list would there be the false statement "you have
  /// no open invitations".
  Future<List<OpenInvitation>> listOpenInvitations({DateTime? now});

  /// §15.3.3: revoke an open invitation. `false` if it does
  /// not exist or was already revoked.
  Future<bool> revokeInvitation(int index, {DateTime? now});

  // ── V4.2 invitation card (§15.2, §15.3, §15.6) — S387 ────────────────
  //
  // Contract with the seam: `mycelium/berichte/S387-API-KARTE.md`. The
  // UI calls only these six; the V4.1 invitation methods above
  // stay until the seam replaces them.

  /// Issues a card for the ACTIVE identity (§15.2, §15.3).
  /// [validity] `null` = default of the kind ([InvitationValidity.defaultFor]).
  /// The card needs no network (§12.4) — a refusal names its reason.
  /// [faceToFace]: for personal handover (QR shown, NFC) —
  /// a request on it is accepted without a second question (§15.5); only for
  /// [InvitationKind.single], and the card then carries no text line.
  Future<InvitationIssueResult> issueInvitationCard({
    InvitationKind kind = InvitationKind.single,
    InvitationValidity? validity,
    String label = '',
    bool faceToFace = false,
  });

  /// §12.4: waits — at most [kInvitationWayInWait] — until the invitation
  /// [id] carries a way in from the open network, and returns its card
  /// rebuilt from the same invitation ([InvitationCard.wayIn] `true`); after
  /// the deadline the card as it stands, with [InvitationCard.wayIn]
  /// `false`. Event-driven in the delivery layer, no polling.
  Future<InvitationIssueResult> awaitInvitationWayIn(String id);

  /// §15.3 "A face-to-face invitation lives 60 s": the front end shows the
  /// face-to-face invitation [invitationId] now — reported only for "show
  /// anyway" (§12.4), the one showing the service cannot know itself; with a
  /// way in the service starts the clock on its own. `false`: the invitation
  /// no longer stands (closed, revoked, spent) and must not be shown.
  Future<bool> reportInvitationShown(String invitationId);

  /// Redeems a pasted or shared invitation text (§15.6)
  /// and sends the contact request. Read error, foreign channel and
  /// expiry come back as [InvitationRedeemOutcome.readError] before
  /// a packet goes out (§15.2, §15.3).
  Future<InvitationRedeemResult> redeemInvitationText(String text);

  /// Like [redeemInvitationText], for the packed card from a
  /// QR code (binary form) or NFC record (§15.2).
  Future<InvitationRedeemResult> redeemInvitationCardBytes(Uint8List packed);

  /// The standing invitations of this identity (§15.3). `items == null`
  /// means unreadable, not empty.
  Future<StandingInvitationsResult> standingInvitations();

  /// §15.3: revoke a standing invitation.
  Future<InvitationRevokeOutcome> revokeInvitationCard(String invitationId);

  /// §15.3 "Bulk revocation": all standing invitations at once.
  Future<InvitationRevokeAllResult> revokeAllInvitationCards();

  // `addPeersFromContactSeed` and `addManualPeer` removed (S399 P1 part C,
  // §11.8: the sources of the first neighbour are closed).
  Future<bool> acceptContactRequest(String nodeIdHex);

  /// §15.3 (S449 G-4): the acceptance of [nodeIdHex] asked for is held — this
  /// device waits for the answer to its invitation list and accepts once it
  /// arrives, without a second tap. Read after [acceptContactRequest]
  /// answered `false`, to tell "held" from "could not accept".
  bool contactAcceptHeld(String nodeIdHex);
  void deleteContact(String nodeIdHex, {required String source});
  void renameContact(String nodeIdHex, String? localAlias);

  /// §14.7.4: withhold this node's delivery status from a contact or group.
  /// Returns false when [entityIdHex] is neither (e.g. a channel).
  bool setWithholdDeliveryStatus(String entityIdHex, bool withhold);

  /// §9.4 "Automatic loading" (§24.4.5): what this chat, group or channel
  /// loads by itself where it deviates from [mediaSettings]. Local,
  /// changeable at any time. Returns false without such a conversation.
  bool setChatAutoLoad(String conversationId, ChatAutoLoad settings);

  // NO SETTER FOR A SEND MODE. Until S389 this held
  // `setSecureMode` — the write side of the switch from the
  // chat settings dialog. §12.1: "The interface offers no
  // delivery-mode control … No per-chat setting, no explanatory dialog,
  // no switch." There is ONE way to send (§3.3); a verb with which the
  // UI chooses a second one therefore cannot exist.

  /// Set/clear a contact's birthday (local metadata only, never broadcast).
  /// Pass null for all three to clear. Triggers calendar birthday re-sync.
  bool setContactBirthday(String nodeIdHex, {int? month, int? day, int? year});

  /// §15.10 (D2 = a): mark a contact so that it never takes a fixed
  /// neighbour seat (§5.2). A property of the contact, not a send mode
  /// (§3.3); local, never distributed. Returns false for an unknown contact.
  bool setContactNeverFixedNeighbour(String nodeIdHex, bool never);

  /// §17 principle, RL-7, D-69: switch "allow calls = disclose IP" for one
  /// contact (on unless switched off, revocable). Held on every own device
  /// (§14.7 Type 8, D-71), never sent to a contact. Returns false for an
  /// unknown contact.
  bool setContactCallsAllowed(String nodeIdHex, bool allowed);

  /// §15.10, §14.7 Type 8 (D-72): the self-declaration `isAdult` of the
  /// identity, held on every own device. Switching it off switches the
  /// opt-in "evaluate channel reports" off too.
  bool setIsAdult(bool adult);

  /// §15.10, §16.5, §14.7 Type 8 (D-72): the opt-in "evaluate channel
  /// reports" of the identity, held on every own device.
  bool setReviewEnabled(bool enabled);

  /// Whether this device may call [nodeIdHex] and ring for it: an accepted
  /// contact with "allow calls" on (`callsAllowedWith`, `call_consent.dart`).
  bool contactCallsAllowed(String nodeIdHex);
  void acceptContactNameChange(String nodeIdHex, bool accept);

  // Group Call state
  GroupCallInfo? get currentGroupCall;
  void Function(GroupCallInfo info)? onIncomingGroupCall;
  void Function(GroupCallInfo info)? onGroupCallStarted;
  void Function(GroupCallInfo info)? onGroupCallEnded;

  // Group Call actions
  /// [invitees]: ring only these members (§18.1.7, the event card's
  /// "everyone who accepted"); `null` rings every member.
  Future<GroupCallInfo?> startGroupCall(String groupIdHex,
      {Set<String>? invitees});
  Future<void> acceptGroupCall();
  Future<void> rejectGroupCall({String reason = 'declined'});
  Future<void> leaveGroupCall();

  /// The user's tap on the own-video button of the running group call
  /// (owner S442 E-22, G-2 a). On the desktop it goes to the daemon, whose
  /// call service opens the camera in the window process (S461 V-2).
  Future<void> toggleGroupVideo();

  /// Whether our own video in the running group call is on.
  bool get isGroupVideoSending;

  // What a peer last said about ITS OWN video (§17.5 `CALL_MEDIA_STATE`).
  // On the desktop the daemon pushes each change (IPC event
  // `peer_call_media_state`, S461 V-2); `null` = nothing heard yet, which
  // is not "video off".
  void Function(PeerCallMediaState state)? onPeerCallMediaStateChanged;
  PeerCallMediaState? peerCallMediaState(String callIdHex, String peerUserIdHex);

  // Call actions
  Future<CallInfo?> startCall(String peerNodeIdHex, {bool video = false});
  Future<void> acceptCall();
  Future<void> rejectCall({String reason = 'declined'});
  Future<void> hangup();
  bool get isMuted;
  void toggleMute();
  bool get isSpeakerEnabled;
  void toggleSpeaker();

  // 1:1 video call actions (§ F-B). Pause/resume is functional wherever a
  // video engine is running; switchCamera answers false on a device with
  // one camera. On the desktop the engine runs in the window process
  // (S461 V-1/V-2), so the IPC client switches its own engine.
  bool get isVideoMuted;
  void toggleVideoMute();
  Future<bool> switchCamera();

  // Network statistics
  NetworkStats getNetworkStats();

  // Contact issue reporting
  Future<ContactIssueReport?> buildContactIssueReport(String contactNodeIdHex);

  // Manual log report (Bug Log)
  //
  // S368: WAS SYNCHRONOUS, and exactly that broke the user's
  // consent. On desktop the implementation of this interface is the
  // IPC bridge; it cannot fetch anything synchronously over the socket and therefore
  // delivered an EMPTY report (version '', log excerpt '', 0 peers). The
  // preview dialog showed this empty report, but what was published was
  // the REAL one from the daemon. The user consented to something other than
  // what was sent. A Future forces every implementation to obtain the real
  // report — or to throw.
  Future<LogReport> buildLogReport();

  /// §16.7 (S407 SK-3): what the system-channel screens, the crash popup,
  /// the log-report and the contact-issue dialog use — four states,
  /// preview, fingerprint question, +1, votes, retraction (S407 SK-4:
  /// `system_channel_service.dart`, over IPC `ipc_system_channels.dart`).
  SystemChannelApi get systemChannelApi;

  // ── Callability assistant / NAT wizard (§25.9) ─────────────────────
  /// Fired when the device holds an offer of the assistant (S440 F13: after
  /// the router's answer at start or network change, the device reachable
  /// by no evidence, a family found not open and nothing granted, not
  /// metered, not dismissed — at most once per start and device). The GUI
  /// then takes it with [takeNatWizardOffer]; the event alone is lost for a
  /// GUI that is not connected.
  void Function()? onNatWizardTriggered;
  /// Takes the offer the service holds (§25.9): `true` once per offer. The
  /// GUI asks when it wires its callbacks (connect, identity switch) and on
  /// [onNatWizardTriggered].
  Future<bool> takeNatWizardOffer();
  /// Fired when the user explicitly requested the wizard via the
  /// connection-status icon tap. Distinct from [onNatWizardTriggered] so
  /// the GUI can bypass the auto-trigger one-shot latch — a deliberate
  /// user tap is always allowed to re-open the dialog, regardless of how
  /// many times the wizard has already shown this session.
  void Function()? onNatWizardUserRequested;
  /// Dismiss the wizard. [durationSeconds] = 0 means forever (never again),
  /// any positive value delays re-trigger by that many seconds (typically
  /// 7 days = 604800).
  Future<void> dismissNatWizard({required int durationSeconds});
  /// Asks the own router anew for a mapping and a pinhole (§7.3) — the
  /// NAT assistant's button "Check now", pressed after the user changed
  /// something at the router — and answers whether this node is reachable
  /// from outside by the delivery layer's evidence: a granted mapping or
  /// pinhole, the open check of §8.1, or a passive proof (§11.8a). Waits
  /// for the router's answer at most 30 s; no loop (S408-LEBENSLAUF P16).
  Future<bool> recheckNatWizard();
  /// Test-only (E2E gui-53): fire [onNatWizardTriggered] directly, bypassing
  /// the 10-min uptime gate, network-condition checks, and the dismissed-flag
  /// in §27.9.1. DOES NOT clear the dismissed flag — the GUI-side latch is
  /// still expected to suppress repeated shows. Use
  /// [testResetNatWizardDismissed] to reset the persistent dismiss window.
  void testForceNatWizardTrigger();
  /// Test-only (E2E gui-53): clear the persistent `nat_wizard_dismissed_until`
  /// flag so the next trigger can re-fire. Pairs with the GUI-level reset
  /// `gui_action('reset_nat_wizard_latch')` invoked from the test harness.
  void testResetNatWizardDismissed();

  // §13.0, §14.6.1 (S449 E-10 way a): a further device of the identity is
  // set up with the 24 words alone — a living device adds it without the
  // user, and every device shows that it joined, with "Lock out". There is
  // no primary device (§14.4).

  /// The enrolment as the interface shows it: the phase of a fresh install,
  /// the joined-device notices, the refusals. In `IpcClient` from the
  /// `get_state` snapshot.
  EnrolmentView get enrolmentView;

  /// Settings → Devices (§14.9.2, D-99): the devices of the user over all
  /// identities, what each does not carry yet, and the backup in the network
  /// of each identity. In `IpcClient` from the `get_state` snapshot.
  UserDevicesView get userDevices;

  /// §14.6.1 step 4 (S449 E-10 way a): the user dismissed the notice "new
  /// device ‹name› has joined" of [deviceIdHex] — for every identity of this
  /// device. Locking the device out ends the notice as well.
  Future<bool> enrolmentJoinedSeen(String deviceIdHex);

  /// On a fresh install: "Lock out other devices" (§13.0, §13.6, S449 K-2 a)
  /// — with a bundle the takeover and the immediate rotation, without one
  /// the recovery case of §13.2.2. The only way into either.
  Future<bool> enrolmentRecoverNow();

  /// §13.3.4 (D-103): the user dismissed the notice that identities were
  /// removed here because a recovery elsewhere retired them — marked as
  /// read on this device only.
  Future<bool> enrolmentRetiredSeen();

  /// §13.7: the user names an index of their own while the search for the
  /// identities of the words runs ("Name the number yourself"); the identity
  /// is created there and looks for its bundle. `false`: run closed, index
  /// carried, deleted or out of range.
  Future<bool> identityRunNameIndex(int index);

  /// §13.7: the user ends the search for the identities of the words — never
  /// automatic. Only then a new identity gets an index (§4.5.1).
  Future<bool> identityRunEnd();

  // The distress call (§13.4, D-160, S448 Notruf P5).

  /// The distress call as the interface shows it: sent and valid until,
  /// the contacts that come back, the warning about the own words (F-3 a),
  /// the calls the user decides (§13.4.4 5) and the add-back suggestions
  /// (F-4 b). In `IpcClient` from the `get_state` snapshot.
  DistressView get distressView;

  /// §13.4.3 "Taking a contact back": the user takes the listed contacts
  /// [contactHexes] back — `null` takes all of them ("one for all"). The
  /// answer (3) returns the pair secret each request carried. `false`: one
  /// of them was not listed or not taken.
  Future<bool> distressTakeBack(List<String>? contactHexes);

  /// §13.4.4 5: the user's act on a call shown with the warning of §15.8 —
  /// [confirm] answers it, otherwise nothing is sent.
  Future<bool> distressAnswer(String callHex, bool confirm);

  /// F-3 a: the user read the warning that the own 24 words were entered on
  /// another device.
  Future<bool> distressOwnWarningSeen();

  /// F-4 b: [send] — one tap sends an ordinary invite of [contactHex] to the
  /// group or private channel [groupHex] (§16.2.2); otherwise the suggestion
  /// is dropped and nothing is sent.
  Future<bool> distressAddBack(String groupHex, String contactHex, bool send);

  // Guardian recovery (Shamir SSS): removed in S398 P1 — D-17 "No social
  // recovery: no guardians, no split secret" (§13.8).

  // Profile description
  String? get profileDescription;
  Future<bool> setProfileDescription(String? description);

  // Media settings
  MediaSettings get mediaSettings;
  void updateMediaSettings(MediaSettings settings);

  // Link preview settings
  LinkPreviewSettings get linkPreviewSettings;
  void updateLinkPreviewSettings(LinkPreviewSettings settings);

  /// The device's master mute (§22.8): no message rings, vibrates or shows a
  /// system notification on this device, for any identity. Stored in the
  /// device database (`notification_silence.dart`).
  bool get masterMute;
  Future<bool> setMasterMute(bool on);

  /// The device's "notification without content" (§22.8, D-49): every
  /// message, invitation and reminder notification shows only that one
  /// arrived. Off by default, stored in the device database
  /// (`notification_content.dart`).
  bool get notificationWithoutContent;
  Future<bool> setNotificationWithoutContent(bool on);

  /// The GUI's device-wide choices (appearance, language, donation banner),
  /// stored in the device database (`gui_device_setting.dart`, §4.5.3).
  Map<String, dynamic> get guiDeviceSettings;

  /// Sets one of them; returns false when nothing could be stored (unknown
  /// field, or no device database yet — first setup).
  Future<bool> setGuiDeviceSetting(String field, Object? value);

  bool get serveBinaryUpdates => true;

  /// Generate an invite link URL for sharing the app (§19.6.4).
  /// Returns the full `http://<public-ip>:<port>/cleona#...` URL with
  /// per-platform hashes and maintainer signatures from the UpdateManifest,
  /// or null if no public IP or no manifest is available yet.
  /// AP-5a: async because on daemon platforms this crosses the IPC boundary.
  /// A synchronous signature forced `IpcClient` to answer `null` forever,
  /// which hid the whole invite block in `share_cleona_dialog.dart`.
  Future<String?> generateInviteLinkUrl();

  // NFC Contact Exchange: crypto keys + sign/verify
  Uint8List? get ed25519PublicKey;
  Uint8List? get mlDsaPublicKey;
  Uint8List? get x25519PublicKey;
  Uint8List? get mlKemPublicKey;
  Uint8List? get profilePicture;
  Uint8List signEd25519(Uint8List message);
  bool verifyEd25519(Uint8List message, Uint8List signature, Uint8List publicKey);
  // `addNfcContact` was dropped (S388-BAU-KONTAKT): the NFC screen exchanges
  // invitation cards and redeems them (§15.5, §15.10) instead of creating a contact
  // without a request.

  // Notification sounds
  /// The notification settings as the side that plays the sounds holds
  /// them. READ through this; a change goes through
  /// [updateNotificationSettings], a preview through [previewRingtone] —
  /// behind an IPC client this object is only a mirror and plays nothing.
  NotificationSoundService get notificationSound;
  /// Replace the notification settings where the sounds are played (§22.8).
  void updateNotificationSettings(NotificationSettings settings);
  /// Play [ringtone] once where the sounds are played (settings UI).
  void previewRingtone(Ringtone ringtone);
  /// Stop a running ringtone preview.
  void stopRingtonePreview();

  // Multi-Device (§26)
  List<DeviceRecord> get devices;
  String get localDeviceId;

  /// §24.4.3 — the transition state of a device lock, for the display.
  ///
  /// A lock does not take effect immediately, but per contact — namely as soon as
  /// this contact has harvested the announcement (§14.6). §24.4.3 demands
  /// for this the parameterised sentence "Device locked — fully in effect once all
  /// contacts are informed (3 of 47 still open)" and adds that the
  /// transition "belongs in the UI, not in a footnote". Until here there was
  /// only the data side (`DeviceLockoutOps.deviceLockoutStates()`,
  /// cleona_service_lockout.dart:464) — tree-wide without a single
  /// consumer. The numbers were kept, the UI never saw them.
  ///
  /// **Abstract, not an extension getter.** [isReady] may be an extension
  /// on [ICleonaService] because there is nothing to transfer there: the
  /// value is derived from `readinessState`, and a second derivation
  /// would be the same calculation twice. Here it is the other way round — there are TWO
  /// real sources: the daemon computes from `_lockouts`, the GUI only has the
  /// snapshot. An extension could serve only one of the two
  /// and would have to guess the other.
  ///
  /// **The name is deliberately not `deviceLockoutStates`.** A class member
  /// of this name would shadow the extension method of the same name on
  /// `CleonaService` (class members take precedence over
  /// extension members), and `service.deviceLockoutStates()` in
  /// `test/smoke/smoke_device_lockout_transition.dart` would then be read as a call
  /// of the getter's result. The getter is therefore called
  /// `deviceLockouts` and forwards to the extension.
  ///
  /// As `List<Map<String, dynamic>>` and not as a type: the value crosses a
  /// JSON boundary, and `LockoutTransition` lives in a `part` of
  /// `cleona_service.dart` — the IPC client would have to import the service
  /// to name it, and that is the dependency direction the wrong way round.
  ///
  /// Keys per entry: `deviceId`, `deviceName`, `startedAtMs`,
  /// `deadlineMs`, `total`, `stillOpen`, `notSent`, `closed`; plus
  /// `closedAtMs` and `closeReason` (`allInformed` or `deadline`) as soon as
  /// the transition is closed.
  List<Map<String, dynamic>> get deviceLockouts;
  void renameDevice(String deviceId, String newName);

  /// Lock a device out of every identity (§14.4, §14.9.2). S422: starts the
  /// co-signing round; the lock-out takes effect when the quorum of the
  /// remaining devices is reached ([coSignRoundView]).
  Future<bool> revokeDevice(String deviceId);

  /// §14.9.2 "Quorum" (S422): the co-signing round this identity waits on —
  /// `lockOut`, `deviceIdHex`, `deviceName`, `have`, `need`, `missing`
  /// (names), `rejected` (names), `unreachable`; `null` without one.
  Map<String, dynamic>? get coSignRoundView;

  /// The user cancels the open co-signing round of every identity of this
  /// device: nothing rotates, nobody is locked out. Returns how many rounds
  /// were open.
  Future<int> cancelCoSign();

  /// §14.6.3 (S422), §13.5.2 (S445): `running` ("reconciling state") and
  /// `olderHistory` — per chat the older history held elsewhere, shown at the
  /// top of that chat: `conversationId`, `holder` (`own_device`, `contact`,
  /// `group`), `name`, `members`, `count`, `bytes`, `held`, `way`,
  /// `availableAtMs`, `tooLarge`, `files`, `fileBytes`, `filesHeld`,
  /// `filesWay`, `filesNotCarried`.
  Map<String, dynamic> get reconcileView;

  /// The user's "Fetch full history" in the chat [conversationId] — from the
  /// own device that holds it, or after a recovery from the contact or the
  /// group members that hold it.
  Future<bool> reconcileFetchHistoryOf(String conversationId);

  /// The user's consent (§24.4.5): fetch the attachments of
  /// [conversationId] as one transfer.
  Future<bool> reconcileFetchAttachmentsOf(String conversationId);

  /// The user's "Re-key identity" (§4.5.4). Completes when the keys changed,
  /// the round for the other devices began (§14.8), or nothing started.
  Future<KeyRotationResult> rotateIdentityKeys();
  void injectTestDevice(String deviceId, String name, String platform);
  /// Test-only (E2E gui-52): snapshot of §26.6.2 package C retry-manager state.
  Map<String, dynamic> testGetKeyRotationRetryState();
  /// Test-only (E2E gui-52): read the delivery state of the rotation
  /// broadcasts now instead of at the next edge (S408-LEBENSLAUF P20: there
  /// is no retry of the app any more; the delivery layer sends again).
  void testForceKeyRotationRetry();

  // Calendar (§23)
  CalendarManager get calendarManager;
  IdentityContext get identity;
  /// Create a calendar event (local CRUD + group invite if applicable).
  Future<String> createCalendarEvent(CalendarEvent event);
  /// Update a calendar event (local CRUD + group update if applicable).
  Future<bool> updateCalendarEvent(String eventIdHex, {
    String? title, String? description, String? location,
    int? startTime, int? endTime, bool? allDay, bool? hasCall,
    List<int>? reminders, String? recurrenceRule,
    bool? taskCompleted, int? taskPriority, bool? cancelled,
    List<String>? attendeeNodeIds,
  });
  /// Delete a calendar event (local CRUD + group delete if applicable).
  Future<bool> deleteCalendarEvent(String eventIdHex);
  Future<void> sendCalendarInvite(CalendarEvent event);
  Future<void> sendCalendarRsvp(String eventIdHex, RsvpStatus status, {int? proposedStart, int? proposedEnd, String? comment});
  Future<void> sendCalendarUpdate(String eventIdHex);
  Future<void> sendCalendarDelete(String eventIdHex);
  // §18.1.5 — the calendar copy at contacts.
  /// Whether Free/Busy is released for the contact [contactNodeIdHex].
  bool isFreeBusyReleased(String contactNodeIdHex);
  /// Releases Free/Busy for [contactNodeIdHex] or withdraws the release;
  /// the copy at that contact is written or deleted accordingly.
  Future<void> setFreeBusyRelease(String contactNodeIdHex, bool released);
  /// The Free/Busy copy [contactNodeIdHex] keeps here: its busy blocks
  /// between [rangeStart] and [rangeEnd] (Unix ms) and the time of its last
  /// change. `null` when that contact has released nothing to this identity.
  Future<PeerFreeBusy?> peerFreeBusy(
      String contactNodeIdHex, int rangeStart, int rangeEnd);
  /// Sets the default level and the per-contact overrides. The releases are
  /// kept — they change only through [setFreeBusyRelease] — and every copy
  /// an override concerns is written anew (§18.1.5).
  Future<void> setFreeBusySettings(FreeBusySettings settings);

  // Polls (§24)
  PollManager get pollManager;
  /// Poll received by a member/subscriber.
  void Function(String pollId, String groupId, String question)? onPollCreated;
  /// Vote tally changed (incoming vote, snapshot, or close).
  void Function(String pollId)? onPollTallyUpdated;
  /// Poll closed/reopened/deleted/updated.
  void Function(String pollId)? onPollStateChanged;
  /// Create a poll locally and fan it out to the group/channel.
  Future<String> createPoll({
    required String question,
    String description,
    required PollType pollType,
    required List<PollOption> options,
    required PollSettings settings,
    required String groupIdHex,
  });
  /// Submit the caller's vote (non-anonymous).
  Future<bool> submitPollVote({
    required String pollId,
    List<int>? selectedOptions,
    Map<int, DateAvailability>? dateResponses,
    int? scaleValue,
    String? freeText,
  });
  /// Submit an anonymous vote via linkable ring signature (§24.4).
  Future<bool> submitPollVoteAnonymous({
    required String pollId,
    List<int>? selectedOptions,
    Map<int, DateAvailability>? dateResponses,
    int? scaleValue,
    String? freeText,
  });
  /// Revoke the caller's anonymous vote so a new anonymous vote can be cast.
  Future<bool> revokePollVoteAnonymous(String pollId);
  /// Close, reopen, add/remove options, extend deadline, or delete a poll.
  Future<bool> updatePoll(String pollId, {
    bool? close,
    bool? reopen,
    List<PollOption>? addOptions,
    List<int>? removeOptions,
    int? newDeadline,
    bool delete,
  });
  /// Convert the winning slot of a DATE poll to a calendar event (§24.5).
  Future<String?> convertDatePollToEvent(String pollId, int winningOptionId);

  /// §18.3.4 rule 3: whether the tally of [pollId] may be shown as final.
  /// On daemon platforms this crosses the IPC boundary, because the answer
  /// depends on the daemon's catch-up state and its clock.
  Future<bool> isPollFinal(String pollId);

  /// §26.6.2 package C: fired when an emergency-key-rotation retry gives up on
  /// a contact (either max attempts reached or the 90d window expired). The
  /// contact is flagged, not removed — the UI should warn the user.
  /// Second argument is the remaining pending count.
  void Function(String contactNodeIdHex, int pendingCount)?
      onKeyRotationPendingExpired;

  /// SR-1 (§7.4b step 6 / §8.3): fired when an accepted emergency key
  /// rotation from a contact reset that contact's verification level —
  /// the UI must surface the key-change warning so a soft re-key is never
  /// followed silently (a valid rotation chain does not prove the rotation
  /// was authorized by the legitimate owner vs. a seed-holding thief).
  /// Args: contact userId hex, display name, whether the level was reset
  /// from a previously verified/trusted state.
  void Function(
          String contactNodeIdHex, String displayName, bool wasVerified)?
      onContactIdentityRotated;

  /// §4.5.4 (D-33, E-A9): a FORK — an envelope under a contact's UserID
  /// carried a rotation chain that does not pass through the keys held for
  /// it: two successors of one key, the old keys are in other hands.
  /// Discarded, never adopted; shown.
  void Function(String contactNodeIdHex, String displayName)? onContactKeyFork;

  /// §7.5: fired when a KEY_ROTATION_BROADCAST is received from a multi-device
  /// contact but the Device-Sig countersig quorum is NOT met. This is the
  /// elevated "possible Primary theft" warning — the standard key-change
  /// warning fires regardless via [onContactIdentityRotated].
  void Function(String contactNodeIdHex, String displayName,
      int tokensPresent, int tokensRequired)? onRotationCoAuthWarning;

  /// §7.5: fired when a Linked Device actively rejects a rotation via
  /// MT_ROTATION_REJECTION_ALERT. Strongest possible theft signal.
  void Function(String contactNodeIdHex, String displayName)?
      onRotationRejectionAlert;

  /// §7.5: fired on a Linked Device when the Primary requests a Device-Sig
  /// countersignature. The UI MUST ask the user and then call
  /// [approveRotation] or [rejectRotation] with the same `rotationHashHex`.
  /// Without a decision the daemon sends NOTHING — a timeout is neither
  /// approval nor rejection (silence is not consent).
  ///
  /// [kind] says what is actually being asked and MUST be reflected in the
  /// dialog text — see [RotationApprovalKind]. For
  /// [RotationApprovalKind.deviceSetChange] the last argument lists the
  /// device node ids (hex) that remain after the change, so the dialog can
  /// name what disappears; it is empty for a key rotation.
  ///
  /// Args: hash hex, requesting device-id hex, occasion, remaining device
  /// node ids (hex).
  void Function(String rotationHashHex, String requestingDeviceIdHex,
          RotationApprovalKind kind, List<String> newDeviceNodeIdHexes)?
      onRotationApprovalRequest;

  /// §7.5: user approved the pending rotation — creates and sends the
  /// Device-Sig countersignature. False if the hash is unknown or expired.
  Future<bool> approveRotation(String rotationHashHex);

  /// §7.5 point 5: user rejected the pending rotation — answers
  /// `rejected=true` and alerts the contacts directly (bypassing the possibly
  /// compromised Primary). False if the hash is unknown or expired.
  Future<bool> rejectRotation(String rotationHashHex);

  /// §7.5: the rotation-approval requests currently awaiting a user decision
  /// on this device, newest last.
  ///
  /// [onRotationApprovalRequest] is a fire-and-forget event: a GUI that is not
  /// running (or not yet connected) when the request arrives never sees it,
  /// and the request then expires unanswered without the user ever being
  /// asked. This getter is the catch-up path — call it once after connecting
  /// and render the result exactly like a live event.
  ///
  /// Entries whose TTL has already elapsed are never returned. Each entry is a
  /// plain JSON-serializable map with these keys:
  ///   * `rotationHashHex`       (String) — pass this to [approveRotation] /
  ///                             [rejectRotation]; it is also the identity of
  ///                             the request, so a live event and a catch-up
  ///                             entry for the same rotation de-duplicate on it.
  ///   * `requestingDeviceIdHex` (String) — device-node-id of the Primary that
  ///                             asked, same value the event carries.
  ///   * `approvalKind`          (String) — [RotationApprovalKind.wireName].
  ///                             The dialog MUST branch on this: a catch-up
  ///                             entry that renders every request as "approve
  ///                             key rotation?" asks for consent under a
  ///                             false description, which is exactly what the
  ///                             discriminator exists to prevent.
  ///   * `newDeviceNodeIdHexes`  (`List<String>`) — devices remaining after
  ///                             the change; only populated for
  ///                             `device_set_change`, empty otherwise.
  ///   * `receivedAtMs`          (int)    — arrival time, epoch milliseconds.
  ///   * `expiresAtMs`           (int)    — epoch milliseconds at which the
  ///                             entry is dropped. Nothing is sent on expiry —
  ///                             a countdown may be shown, but running out is
  ///                             not a rejection.
  Future<List<Map<String, dynamic>>> getPendingRotationApprovals();

  // Media archive — share identity and narrowing (§21.6, S394). The
  // status map carries no secret: identity state, the pin SHORTENED, the
  // captured networks, and whether this platform reads the SSID for free.
  Future<Map<String, dynamic>?> getArchiveShareStatus();

  /// Forgets the share pin; the next run pins anew. Deletes nothing.
  Future<bool> rebindArchiveShare();

  /// Adds the network this device is in now to "only in this network";
  /// returns the captured entry or `null`.
  Future<Map<String, dynamic>?> captureArchiveNetwork();

  /// Removes the network narrowing.
  Future<bool> clearArchiveNetworks();

  // Media archive — the setting itself (§21.6, S410 E10). The service holds
  // it in the identity's store, per identity (S407-E9); on Linux/Windows the
  // settings screen reaches it only through these three. The share password
  // crosses ONE way: typed by the user, handed to the service; it is never
  // handed back — not in [getArchiveSettings], not in a test answer.

  /// The stored setting without password and pin, or the defaults if none
  /// is stored; `null` if it cannot be read (IPC down, store unreadable) —
  /// the screen then writes nothing, so that defaults never overwrite a
  /// setting that exists.
  Future<ArchiveSettingsView?> getArchiveSettings();

  /// Stores [config] as this identity's archive setting. [password]:
  /// `null` keeps the stored password, `''` removes it, anything else
  /// replaces it. The pin and "only in this network" are the service's own
  /// and are kept from the store, whatever [config] carries. The setting
  /// takes effect when this returns (S410 follow-up): switched on or off,
  /// new ages, budget and interval at once; another share at the end of a
  /// running archive run or retrieval. `false` if nothing could be written.
  Future<bool> setArchiveSettings(ArchiveConfig config, {String? password});

  /// "Test connection" with the STORED setting, run where the password
  /// lies. `null` if no share is configured or nothing could be asked.
  Future<({bool reachable, ShareIdentityState? identity})?> testArchiveShare();

  /// The `authorized_keys` line of this identity's own SSH key for an SFTP
  /// share (S423 A-1); with [create] the key is created first if there is
  /// none. `null`: no key yet (without [create]) or none obtainable. The
  /// private half never leaves the service. Offered on Android/iOS, which
  /// have no account key (`ArchiveTransport.forProtocol`); the desktop logs
  /// in with its operating-system account's keys and/or the password.
  Future<String?> archiveSftpPublicKey({bool create = false});

  // Retrieval of an archived original (§21.6, S398-W4). FROM THE SHARE,
  // never via the network: no packet, no receipt, no post box entry. The
  // answer only says whether a fetch IS RUNNING; the progress and the end
  // come through the two callbacks (a large file over SMB takes minutes).

  /// Starts fetching [messageId]'s original back from the share.
  /// [ArchiveRetrievalStart.unavailable] carries the reason in `error`
  /// (machine-level, untranslated — the surface picks its own words).
  Future<({ArchiveRetrievalStart start, String? error})>
      requestArchiveRetrieval(String messageId);

  /// Progress of a running retrieval; [totalBytes] <= 0 means unknown.
  void Function(String messageId, int bytesTransferred, int totalBytes)?
      onArchiveRetrieveProgress;

  /// The run for [messageId] ended ([ok] = the original is back). Fired
  /// once per run, not once per request.
  void Function(String messageId, bool ok)? onArchiveRetrieveDone;

  /// The tier-2 preview (§21.6, up to 50 KB) of [messageId], or `null` when
  /// the medium is on another tier or has none (video). Asked by the
  /// placeholder tile when it draws; the mini travels with the message
  /// (`UiMessage.archiveMiniBase64`), the preview does not (S407-VORSCHAU).
  Future<Uint8List?> getArchivePreview(String messageId);

  // Voice transcription (§21.7, S405 A-6). The service that transcribes
  // holds the settings and the model files; on Linux/Windows that is the
  // daemon, so the settings screen goes through these three and never
  // reaches for the service object itself. No path and no secret crosses.

  /// What the transcription settings screen shows; `null` if the service
  /// cannot be asked (IPC down).
  Future<TranscriptionStatus?> getTranscriptionStatus();

  /// Stores language and retention in the identity's store (D-94: the
  /// identity's part). The language is the shared identity setting (§14.7
  /// Type 8) and goes to the other own devices when it changed; the
  /// retention stays on this device. `false` if a value is not valid or
  /// nothing could be written.
  Future<bool> setTranscriptionSettings({
    required String language,
    required int retentionDays,
  });

  /// Stores the model size (`tiny`/`base`/`small`) for the whole DEVICE
  /// (D-94, `device.db`): every identity transcribes with it. Nothing is
  /// sent. `false` if the size is not valid or nothing could be written.
  Future<bool> setTranscriptionModel(String modelSize);

  /// Starts downloading the model of [modelSize] (`tiny`/`base`/`small`).
  /// Answers whether a download was started; progress and end come
  /// through [onTranscriptionStatusChanged] and [getTranscriptionStatus].
  Future<bool> downloadTranscriptionModel(String modelSize);

  /// The status changed while a download runs (status or a whole percent).
  void Function(TranscriptionStatus status)? onTranscriptionStatusChanged;

  // Translation of incoming posts (§21.7a, D-64, owner S457 E-17). It runs
  // where the identity's store is — the daemon on Linux/Windows/macOS —
  // and sends nothing anywhere; only a model download on the user's click
  // reaches Mozilla. The surface passes its app language; the service
  // recognises the post's language itself.

  /// Translates the incoming post [messageId] into [targetLanguage] (an
  /// app locale code) and switches the translation on. A missing model is
  /// an answer ([TranslationOutcome.modelMissing]), never a download.
  Future<MessageTranslationResult> translateMessage(
      String conversationId, String messageId, String targetLanguage);

  /// The switch of a post: `false` shows the original again.
  Future<bool> setMessageTranslationShown(String messageId, bool shown);

  /// The posts of [conversationId] whose translation into [targetLanguage]
  /// is switched on, by message id.
  Future<Map<String, MessageTranslationView>> shownTranslations(
      String conversationId, String targetLanguage);

  /// The translation models of this device; `null` if the service cannot
  /// be asked (IPC down).
  Future<TranslationModelStatus?> getTranslationModelStatus();

  /// Starts downloading the missing directions between [sourceLanguage]
  /// and [targetLanguage] (catalog codes). Answers whether it started;
  /// progress and end come through [onTranslationStatusChanged].
  Future<bool> downloadTranslationModels(
      String sourceLanguage, String targetLanguage);

  /// Deletes one model direction from this device.
  Future<bool> deleteTranslationModel(String from, String to);

  /// The model state changed (download progress, end, deletion).
  void Function(TranslationModelStatus status)? onTranslationStatusChanged;

  /// The user's "reconnect" of the connection sheet (v4_2 §25.7): the edge
  /// "network change" of §11.8.2, through its one entry
  /// (`networkChangeEdge`, `mycelium_seam.dart`) — for the whole host, with
  /// the router mapping (§7.3). Answers `debounced` (bool),
  /// `remainingSeconds` (int, only when debounced).
  Future<Map<String, dynamic>> reconnect();

  Future<void> stop();
}

/// §22.7.2 — the ONE predicate on which the functional gates hang.
///
/// **Why an extension and not a getter on the interface.**
/// §22.7.2 demands literally: "UI and service layer query the **same**
/// getter; two independent copies of the same gate are impermissible."
/// Exactly two copies existed until AP-5 — `contact_issue_reporter.dart:98`
/// (`_service.peerCount > 0`) and `contact_issue_dialog.dart:23`
/// (`service.peerCount > 0`): the same question, answered twice, and
/// both answers from an acquaintance count instead of from a
/// placement proof.
///
/// An abstract getter on [ICleonaService] would have brought the second copy
/// back, only one level deeper: `CleonaService` and `IpcClient`
/// implement the interface with `implements`, so they inherit
/// no body and would each have to write one. An extension
/// CANNOT be overridden — it is the only definition tree-wide,
/// and that is not convenience here, but the
/// assurance itself.
///
/// The comparison is deliberately against [kReadinessReady] and not against
/// a literal; the name equality with `Readiness.ready` is held by
/// `test/smoke/smoke_delivery_api.dart`.
extension ReadinessGate on ICleonaService {
  /// Whether placing with redundancy is possible (§22.7.1).
  bool get isReady => readinessState == kReadinessReady;
}

/// §24.4.2 — responses of [ICleonaService.setDataSaver].
///
/// As strings because the value crosses the JSON boundary of the IPC: an
/// enumeration would have to be mapped to a name there anyway,
/// and two mappings are one more than necessary.
const String kDataSaverOk = 'ok';
