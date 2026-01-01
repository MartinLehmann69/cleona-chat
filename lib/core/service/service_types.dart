import 'dart:convert';
import 'dart:typed_data';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex, hexToBytes;
import 'package:cleona/core/log/log_redaction.dart';
import 'package:cleona/core/moderation/moderation_config.dart' show ReportCategory;
import 'package:cleona/core/services/key_change_policy.dart' show KeyChangeOutcome;
import 'package:mycelium/media.dart' show kInlineLimit;

/// Sender-side edit window (§21.5.1): the edit button disappears 15 minutes
/// after the original. One value for the service and the chat screen.
const int kSenderEditWindowMs = 15 * 60 * 1000;

/// Members a new group needs besides its owner (§16.2.2, owner decision
/// 13.10.2026): with one other person the conversation is a direct chat.
/// Only creation is bounded — an invitation into a smaller group from an
/// older 4.2 device is still taken (D-21, 4.2.x compatibility).
const int kGroupMinOtherMembers = 2;

/// Whether a group with [otherMembers] members besides its owner may be
/// created (§16.2.2). One rule for the service and the create dialog.
bool groupCreationAllowed(int otherMembers) =>
    otherMembers >= kGroupMinOtherMembers;

/// [GroupInfo.aloneQuestion]: the own identity is the only member left and
/// the question whether to delete the group waits (§16.2.2).
const String kGroupAloneDue = 'due';

/// [GroupInfo.aloneQuestion]: the question was asked and the group kept.
const String kGroupAloneAnswered = 'answered';

/// The description of a group or private channel, in characters (§16.2.2;
/// the bound of the profile update, §15.8 "description ≤ 500 characters").
const int kGroupDescriptionAtMost = 500;

/// The image of a group or private channel, in bytes (§16.2.2; the bound of
/// the profile picture, §15.8 "picture ≤ 64 KB", which a 1:1 delivery
/// already carries — `setProfilePicture`). One value for the service, the
/// receiving side and the screen that picks the image.
const int kGroupPictureAtMost = 64 * 1024;

// S438 (inventory W3 C8): `SendLeg` (a V3 `NetworkPacket` per recipient
// device, for retransmitting CALL_INVITE) fell — nothing filled it.

/// UI tag enum, decoupled from the wire layer; persisted by ordinal
/// [wireValue]. V3 wire frames use `MessageType` exclusively — this enum
/// is purely UI/persistence-internal.
enum UiMessageType {
  // Content payloads
  text(0),
  image(1),
  video(2),
  gif(3),
  voiceMessage(4),
  file(5),
  // Group lifecycle
  groupInvite(6),
  groupLeave(7),
  // Channels
  channelPost(8),
  channelInvite(9),
  channelLeave(10),
  channelRoleUpdate(11),
  // Identity
  identityDeleted(12),
  // Calendar
  calendarInvite(13),
  calendarRsvp(14),
  calendarUpdate(15),
  calendarDelete(16),
  // Polls
  pollCreate(17),
  // Calls: the missed-call message (§17.2); its text is an i18n key
  // (`lib/core/calls/missed_call.dart`).
  callMissed(18),
  ;

  final int wireValue;
  const UiMessageType(this.wireValue);

  /// Decode from persisted int. Falls back to [UiMessageType.text] for unknown
  /// values (forward-compatible: a future wire-only type accidentally landing
  /// in a UiMessage blob shouldn't crash UI).
  static UiMessageType fromInt(int v) {
    for (final t in UiMessageType.values) {
      if (t.wireValue == v) return t;
    }
    return UiMessageType.text;
  }
}

/// Message delivery status — **the four states of §9.1, and no fifth.**
///
/// ── THE SET IS THE STATEMENT ────────────────────────────────────────
///
/// v4_2 §9.1 lists exactly four states and says about them: "That is the
/// complete set, and an implementation must not extend it. Every
/// additional state is a transition that can be wrong, and a state with
/// no consumer is a defect waiting to happen."
///
///   `resting`    created, not yet gone out        — waiting mark
///   `inTransit`  gone out, no receipt             — ONE tick
///   `delivered`  the recipient has acknowledged (§9.2) — TWO ticks
///   `failed`     given up; no rung has carried    — warning mark
///
/// §12.2 maps them one to one onto the four marks, and only
/// `failed` carries a user action ("retry").
///
/// **`inTransit` also covers "resting in the post box"** (§9.1). The
/// sender does not learn which rung of the ladder carried, and
/// does not need to learn it — therefore there is no further step between "gone out"
/// and "acknowledged".
///
/// **A recipient who is offline is NOT an error** (§9.1). The
/// message stays `inTransit` as long as it rests in the post box;
/// `failed` is reserved for the case that no rung has carried it.
///
/// ── WHAT FELL ON 16.09.2026, AND WHY (S390, finding B-4) ────────────
///
/// Until here SIX values stood here, and the reasoning in the header
/// cited the V4.1 line. Since 15.09.2026 `CLAUDE.md` names
/// `Cleona_Chat_Architecture_v4_2.md` as the spec, and §9.1 lists four.
///
///   `placed`    was the placement proof of the V4.1 layer (">= 2
///               placement acknowledgments from independent relays").
///               §9.1 does not know it: it tells the sender which
///               rung has carried. It falls into `inTransit`.
///               **The one tick hung on it** — and because mycelium never
///               produced it, `in transit` could not be displayed in the UI
///               at all (finding B-4).
///   `expired`   was a fifth, TERMINAL state that a clock set after
///               14 days. §9.3 forbids it literally: "There is
///               no timer that expires messages and no background retry
///               loop." It falls WITHOUT REPLACEMENT (owner decision
///               16.09.2026). The action "retry" now hangs where
///               §12.2 lists it: on `failed`.
///   `read`      is not a DELIVERY state. A read mark is a
///               mark — it does not disappear, it changes its
///               carrier: [UiMessage.readByRecipient] (outgoing, from
///               the recipient's read receipt) and
///               [UiMessage.readReceiptSent] (incoming, the flag that
///               the own read receipt has already gone out).
///
/// The words are those of §9.1 and no longer those of the seam: the
/// delivery layer `mycelium/lib/message.dart` keeps the same four under
/// `resting`/`inTransit`/`delivered`/`failed`, and
/// `cleona_service_mycelium.dart::_myceliumStatusFor` maps them one to one.
/// Two vocabularies for four states are enough; a third
/// (`SendOutcome`) no longer exists.
enum MessageStatus {
  /// §9.1: created, not yet gone out. Waiting mark (§12.2).
  ///
  /// The only INITIAL state — a message comes here when it is
  /// created, and never back again (see [MessageStatusGuard]).
  resting('resting'),

  /// §9.1: gone out, no receipt yet. ONE tick (§12.2).
  ///
  /// **Post box INCLUDED.** A message that rests with three neighbours
  /// and waits for a recipient who is away for a week stays on this value
  /// for a week — that is §9.1 and not an error.
  inTransit('inTransit'),

  /// §9.1/§9.2: the recipient has acknowledged — sealed and signed in the
  /// seal. TWO ticks (§12.2).
  delivered('delivered'),

  /// §9.1: given up, no rung has carried. Warning mark (§12.2),
  /// and the ONLY state with a user action ("retry").
  ///
  /// **Never for a recipient who is merely offline.**
  failed('failed');

  const MessageStatus(this.wireName);

  /// Stable identifier on the IPC boundary AND inside `conversations.json(.enc)`.
  ///
  /// Deliberately a string and not the enum index: both payloads are JSON, and
  /// the member set has changed twice (nine V3 values -> six V4.1 values ->
  /// four V4.2 values). Without a stable name the meaning of every
  /// transmitted and every persisted status value would have shifted silently
  /// at exactly those moments. Mirrors [RotationApprovalKind.wireName].
  final String wireName;

  /// Decode from a wire or persistence value.
  ///
  /// Accepts a [wireName] string. **Only that.**
  ///
  /// ── THE FALLBACK DEPENDS ON THE SIDE, AND MUST (§9.1) ───────────────
  ///
  /// A status name that THIS version does not know — a state that still
  /// carries `placing`/`placed`/`read`/`expired`, a corrupted store,
  /// a hand-edited record — may neither throw nor
  /// silently claim a delivery. A profile that no longer loads after
  /// an update is a total loss; therefore nothing throws
  /// here.
  ///
  /// **Outgoing -> [failed].** That is the only one of the four values that
  /// can be right for a record read from disk:
  ///
  ///   * [resting] and [inTransit] are LIVE states. They are
  ///     updated by `_myceliumStatusFor` or `_statusFor` from an outgoing entry,
  ///     and that outgoing entry lives in working memory
  ///     (`_myceliumOutbounds`, capped). Behind a loaded record
  ///     there is none — the message would rest on a promise that
  ///     nobody can redeem anymore.
  ///   * [delivered] would be a claim about the recipient that no
  ///     proof covers (§9.2: only the sealed receipt leads there).
  ///   * [failed] claims nothing about the network, is the honest
  ///     statement ("nobody carries this anymore") and carries, per §12.2, the
  ///     gesture the user needs here: "retry".
  ///
  /// **Incoming -> [delivered].** For a record on the own
  /// disk this is an observation, not a claim: it is there.
  ///
  /// An `int` takes the same path. The frozen V3.2 index table
  /// fell with S368 and does not return — there are no old profiles on
  /// this line (`FirstStartWipe`, owner 05.09.2026).
  static MessageStatus fromWire(Object? value, {required bool isOutgoing}) {
    final fallback =
        isOutgoing ? MessageStatus.failed : MessageStatus.delivered;
    if (value is String) {
      return _byWireName(value) ?? fallback;
    }
    return fallback;
  }

  static MessageStatus? _byWireName(String name) {
    for (final s in MessageStatus.values) {
      if (s.wireName == name) return s;
    }
    return null;
  }
}

extension MessageStatusGuard on MessageStatus {
  /// The transition gate of the four states (§9.1, §9.2, §9.3).
  ///
  /// Four rules carry it, and each one is in the spec:
  ///
  /// 1. **A state never goes to itself.** That is no transition,
  ///    and the caller depends on whether `onStateChanged` fires.
  /// 2. **[MessageStatus.resting] is a pure START.** "created, not
  ///    yet sent" (§9.1) — what has gone out cannot become
  ///    unsent again. Nothing leads back.
  /// 3. **[MessageStatus.delivered] is TERMINAL.** The receipt of §9.2
  ///    is sealed and signed in the seal; it is a proof, and a
  ///    proof is not overtaken. A duplicate receipt is ignored per §9.2
  ///    anyway.
  /// 4. **[MessageStatus.failed] is NOT terminal.** §9.2 lists "an
  ///    acknowledgement for an unknown identifier is the expected
  ///    consequence of a retry crossing a late answer": a receipt
  ///    can arrive after giving up, and it is the same proof as
  ///    before. Pinning a message that the recipient demonstrably has to
  ///    a warning mark would be the untruth. And the
  ///    caller may put it out again at an edge
  ///    (`failed -> inTransit`).
  ///
  /// **`expired` no longer exists, and with it no terminal
  /// state that a clock produces** (§9.3: "There is no timer that
  /// expires messages and no background retry loop.").
  bool canTransitionTo(MessageStatus next) {
    if (this == next) return false;
    // (3) Proof beats everything, and nothing beats the proof.
    if (this == MessageStatus.delivered) return false;
    // (2) No path leads back to the start.
    if (next == MessageStatus.resting) return false;
    // resting, inTransit and failed may do everything that (2) and (3) allow.
    return true;
  }
}

// ── THE ONE RULE for the display of an outgoing message over its legs ────
//
// §16.2.3: "The state shown for a group message is the weakest across all
// members, using the four states of §9.1". §21.5.5: "visible `delivered`
// only once every leg has received a delivery-receipt cell and no leg is
// withholding". Owner decision 30.10.2026 (S410 finding 8, variant A):
// `failed` is the weakest of the four — a message one member did not get is
// shown with the warning mark, not with one tick.
//
// Until S410 two rules stood side by side: the register path took failed
// legs out of the ranking (`failed` only when EVERY leg failed), the receipt
// path counted them (never `delivered`). A message with one failed leg thus
// stood on one tick for good — neither two ticks nor the warning mark
// (`mycelium/berichte/S410-FIX-LAUF4.md`, finding 8). Every path that
// changes the display of an outgoing message now goes through
// [legDisplayState] and [weakestLegState].

/// Rank of the four states for [weakestLegState]: `failed` is the weakest
/// (§16.2.3 read word for word, owner decision 30.10.2026).
int legStateRank(MessageStatus s) => switch (s) {
      MessageStatus.failed => 0,
      MessageStatus.resting => 1,
      MessageStatus.inTransit => 2,
      MessageStatus.delivered => 3,
    };

/// What ONE leg of a group or channel message contributes to the display.
///
/// The one leg of a message in a conversation of two goes by the same rule.
///
/// * [receipted]: the member's acknowledgement for the display arrived,
///   proven (§9.2) — the display mark on the acknowledgement of the delivery
///   layer, or from a peer of an earlier 4.2 version its delivery receipt.
///   In a group the member is then in `UiMessage.deliveredBy`. It wins over
///   the register: a leg that had no way and reached the member later (§9.5
///   catching up) is delivered.
/// * [withheld]: it said that the display is withheld (§21.5.5) — the leg
///   never contributes a visible `delivered`; it stands on `inTransit`.
/// * [register]: the state of the leg in the delivery layer, `null` when
///   the leg is not known there (displaced, or a new run of the app).
///   `delivered` there without the display mark is `inTransit` here
///   (§21.5.5 "`in transit` → `delivered` only on an acknowledgement that
///   carries the display mark and does not withhold").
MessageStatus? legDisplayState({
  required bool receipted,
  required bool withheld,
  required MessageStatus? register,
}) {
  if (receipted) {
    return withheld ? MessageStatus.inTransit : MessageStatus.delivered;
  }
  if (register == MessageStatus.delivered) return MessageStatus.inTransit;
  return register;
}

/// The display state over all [legs] (`null` = that leg is not known), or
/// `null` when nothing may change.
///
/// The weakest known leg counts, `failed` below `resting` (§16.2.3).
/// `delivered` comes only with [deliveredAllowed] — for a group message
/// `UiMessage.isFullyDelivered` (every leg receipted, none withholding,
/// §21.5.5); a leg that is not known here is no proof, so the previous
/// value stays.
MessageStatus? weakestLegState(Iterable<MessageStatus?> legs,
    {required bool deliveredAllowed}) {
  MessageStatus? weakest;
  for (final s in legs) {
    if (s == null) continue;
    if (weakest == null || legStateRank(s) < legStateRank(weakest)) {
      weakest = s;
    }
  }
  if (weakest == MessageStatus.delivered && !deliveredAllowed) return null;
  return weakest;
}

// ── Control works per file, not on the display over the legs ────────────
//
// Since the rule above a group or channel file is shown `failed` when ONE
// member's leg had no way (§16.2.3), while it lies in the network for every
// other member. What steers the file's own course — the line of a member
// (§9.4 "nothing overtakes a file", D-34) and the resumption of its sending
// record — asks the FILE's outcome, never that display (S410 finding 8).

/// Did the file of a line slot fail? [kept] is the outcome its release
/// stored (`'failed'`, `_fileOrderRelease`); without one (not released yet,
/// or a line written before S410) the display counts only where it is the
/// file's own state: [oneLeg] (1:1).
bool fileSlotFailed(Object? kept,
    {required bool oneLeg, required MessageStatus display}) {
  if (kept is bool) return kept;
  return oneLeg && display == MessageStatus.failed;
}

/// Does a sending record of a file end at its resumption? `delivered`
/// always; `failed` only where it is the file's own state ([oneLeg], 1:1).
/// A group or channel file's own failure drops its record where it fails.
bool transferRecordEnds(MessageStatus display, {required bool oneLeg}) =>
    display == MessageStatus.delivered ||
    (oneLeg && display == MessageStatus.failed);

/// The running transfer of a media message beside its delivery state
/// (§22.5.1 "Media and delivery state"): shown as progress, never folded
/// into the four states of §9.1: `negotiating` → `streaming n %` |
/// `seeding n %` → `available`, and `collecting` at the recipient.
///
/// | Phase | Side | Meaning |
/// |---|---|---|
/// | `negotiating` | both | lane 2 announced, waiting for the recipient's request / a volunteer / the offer (§17.6) |
/// | `streaming` | sender | pieces go through the volunteer, percent of pieces sent (lane 2) |
/// | `seeding` | sender | pieces go to the holders, percent of pieces sent (lane 3) |
/// | `available` | sender | the stream finished, or every piece lies with a holder |
/// | `collecting` | recipient | pieces arrive (stream or holders), percent of stripes complete |
enum TransferPhase {
  negotiating('negotiating'),
  streaming('streaming'),
  seeding('seeding'),
  available('available'),
  collecting('collecting');

  const TransferPhase(this.wireName);

  /// Stable name over IPC — never the index (§22.5.1, same reason as
  /// [MessageStatus.wireName]).
  final String wireName;

  /// `null` for an unknown name — the receiver then shows no progress
  /// instead of a wrong one.
  static TransferPhase? fromWire(Object? v) {
    for (final p in values) {
      if (p.wireName == v) return p;
    }
    return null;
  }
}

/// The last progress of one running transfer (§22.5.1), as the service, the
/// IPC client and the surface keep it.
///
/// [done] of [total] are parts — stripes (§9.4), the unit of the reason
/// "incomplete (x of y stripes)": at the recipient the stripes complete,
/// at the sender the pieces handed over counted in stripes
/// (`kPiecesPerStripe` pieces each), so both ends show the same total.
/// `total == 0`: no count known (`negotiating`, or a daemon/GUI that does
/// not send one) — the surface then shows [percent] (S436 F2).
typedef TransferProgress = ({
  TransferPhase phase,
  int percent,
  int done,
  int total,
});

/// What became of a report (§16.4 "Reports", §16.5 "Feed-in"; S444 K5).
///
/// A report is an object of the moderation channel, signed by the
/// registered role pseudonym; it leaves the device whole in the cover
/// stream, bundled with third-party reports ([fedIn]). Until S444 there was
/// no carrier, and the best case was "not sent" (S398-W4) — that state is
/// gone with the carrier.
enum ChannelReportOutcome {
  /// Signed and handed to the cover stream; the device feeds it in again at
  /// the edges until two other nodes named it (§16.4 "Reports").
  fedIn('fed_in'),

  /// The role pseudonym has no effective registration yet: none, no age,
  /// younger than 7 days (beta 2 minutes), or lapsed (§16.4 "Report
  /// qualification").
  notRegistered('not_registered'),

  /// The channel has no directory entry this device holds — a channel
  /// created before directory entries, or one not known here (§16.3).
  notInDirectory('not_in_directory'),

  /// 5 reports per day already filed (§16.4 report rate limit).
  rateLimited('rate_limited'),

  /// A report of this pseudonym on this channel and category (or post)
  /// still counts; a further one counts only after the case is closed
  /// (§16.4 "exactly one report per pseudonym counts").
  alreadyReported('already_reported'),

  /// The CSAM reporting bond of an own CSAM report runs (§16.6).
  bondActive('bond_active'),

  /// CSAM: registration younger than 30 days (beta 6 minutes) or without
  /// the over-18 flag (§16.4 "CSAM reporter qualification").
  notQualified('not_qualified'),

  /// Wrong number of evidence posts (§16.4: 3–10).
  evidenceInvalid('evidence_invalid'),

  /// The command did not reach the service (no daemon, no identity).
  unavailable('unavailable');

  const ChannelReportOutcome(this.wireName);

  /// Stable name over IPC — never the index.
  final String wireName;

  static ChannelReportOutcome fromWire(Object? v) {
    for (final o in values) {
      if (o.wireName == v) return o;
    }
    return unavailable;
  }
}

/// Why a file transfer failed (v4_2 §9.4 "Reasons", D-34, S398-W1). Sender
/// and recipient show the same reason (§12.2 "warning mark and its reason").
///
/// | Reason | Where it arises |
/// |---|---|
/// | `noHolder` | lane 3: no holder accepted a piece |
/// | `noRoute` | the delivery layer took nothing (`sendToUser` false) |
/// | `consentMissing` | lanes 2/3 without the consent of §24.4.5 |
/// | `tooLarge` | above what a transfer can carry |
/// | `incomplete` | the recipient could not assemble it (x of y stripes) |
/// | `holdersGone` | every holder had nothing, or `TTL_media` passed |
/// | `senderGaveUp` | the sender gave up after its announcement |
enum FailureReason {
  noHolder('noHolder', 1),
  noRoute('noRoute', 2),
  consentMissing('consentMissing', 3),
  tooLarge('tooLarge', 4),
  incomplete('incomplete', 5),
  holdersGone('holdersGone', 6),
  senderGaveUp('senderGaveUp', 7);

  const FailureReason(this.wireName, this.code);

  /// Stable name over IPC and in the store — never the index (§22.5.1).
  final String wireName;

  /// Stable byte in `MT_MEDIA_ABORT` (`cleona_service_transfer.dart`).
  final int code;

  /// `null` for an absent or unknown name — no reason is better than a
  /// wrong one.
  static FailureReason? fromWire(Object? v) {
    for (final r in values) {
      if (r.wireName == v) return r;
    }
    return null;
  }

  static FailureReason? fromCode(int c) {
    for (final r in values) {
      if (r.code == c) return r;
    }
    return null;
  }
}

/// Media download state for two-stage media delivery.
enum MediaDownloadState {
  none('none', 0),
  announced('announced', 1),
  downloading('downloading', 2),
  completed('completed', 3),
  failed('failed', 4);

  const MediaDownloadState(this.wireName, this.mergeRank);

  /// Stable identifier on the IPC boundary AND inside `conversations.json(.enc)`.
  ///
  /// Same reasoning as [MessageStatus.wireName] (MIGRATION §5.1, package
  /// AP-4a): both payloads are JSON, and V4 replaces two-stage media delivery
  /// with the four stages of V4 §5.5 — the members of this enum, and hence
  /// their index order, change for certain. AP-4b (MIGRATION §5.1d) pulls this
  /// sibling of the AP-4a trap forward, because it rides in the very same
  /// `UiMessage.toJson`.
  final String wireName;

  /// Merge order for the deduplication path in
  /// `cleona_service.dart::_addMessageToConversation` ("prefer the newer/stronger
  /// state" when Store-and-Forward replays an envelope).
  ///
  /// Frozen as an explicit literal because it used to be `index`: the merge
  /// rule silently depended on the declaration order, and that order is about
  /// to change. The values reproduce the V3.2 order exactly — including
  /// `failed` outranking `completed`, which is the behaviour as measured, not
  /// a judgement about it (MIGRATION §5.1d).
  final int mergeRank;

  /// Decode from a wire or persistence value.
  ///
  /// Accepts a [wireName] string. Absent, unknown or wrongly typed values map
  /// to [none] — the value an absent field already produced, and never a
  /// throw: `MediaDownloadState.values[...]` used to raise a RangeError,
  /// which aborted the whole conversation load.
  ///
  /// ── S368: THE INDEX PATH IS GONE ────────────────────────────────────
  ///
  /// As in [MessageStatus.fromWire] an `int` branch with a
  /// frozen V3.2 order for "profiles written before AP-4b" stood here.
  /// Such profiles do not exist on this line (owner, 05.09.2026:
  /// "There are no old profiles!!"), and `FirstStartWipe` lets none
  /// through to here. An `int` is thus an unreadable value like any
  /// other and lands on [none].
  static MediaDownloadState fromWire(Object? value) {
    if (value is String) {
      return _byWireName(value) ?? MediaDownloadState.none;
    }
    return MediaDownloadState.none;
  }

  static MediaDownloadState? _byWireName(String name) {
    for (final s in MediaDownloadState.values) {
      if (s.wireName == name) return s;
    }
    return null;
  }
}

/// Call state visible to UI.
enum CallState { idle, ringing, inCall, ended }

/// Call direction.
enum CallDirection { outgoing, incoming }

/// Group call state visible to UI.
enum GroupCallState { idle, inviting, ringing, inCall, ended }

/// Why a peer is not sending video right now (§17.5, Spec-Erratum E2).
///
/// The Dart-side mirror of the wire enum `VideoOffReason`. It exists so that
/// nothing above the protocol layer has to import the generated protobuf —
/// `lib/ui/` imports none today and should not start here. It lives in this
/// file (not in `cleona_service.dart`) because the sender side,
/// `call_service.dart`, names it too (S399).
///
/// **Invariante I12.** Every value describes the *sender's own* transmission.
/// None of them is an instruction, a permission or a prohibition aimed at the
/// peer, and no such value may be added: Cleona has no message with which one
/// side can switch the other side's camera off.
enum CallVideoOffReason {
  /// No reason was given, or the peer sent a reason this build does not know.
  ///
  /// Treated as "no picture, and we cannot say why". It is deliberately **not**
  /// folded into [userDisabled]: claiming the peer chose this, when the wire
  /// said something we could not read, would state intent as fact. Forward
  /// compatibility depends on this staying distinct — see the extension rule
  /// in `proto/app_payloads.proto::VideoOffReason`.
  unspecified,

  /// The peer switched their own video off. A deliberate act, not a fault.
  userDisabled,

  /// The peer cannot send: no supported encoder step produces frames that fit
  /// under the current per-frame ceiling. Wire form of
  /// `CLEONA_VIDEO_ERR_RATE_UNACHIEVABLE` (`native/cleona_video/cleona_video.h`,
  /// Spec-Erratum E1), raised by the rate control of V1.17.
  ///
  /// The display for this must differ from [userDisabled] — that difference is
  /// the entire point of E2.
  bandwidthInsufficient,

  /// The peer's device has no video path at all — no capture/encode path,
  /// no video backend, or a build without a video engine (the desktop
  /// daemon, §17.5 "desktop video calls remain audio-only"). A property of
  /// the device: a better connection does not change it. Wire:
  /// `VIDEO_OFF_REASON_NOT_SUPPORTED` (S399, owner C8).
  notSupported,

  /// The peer's device can do video, but it could not be started in this
  /// call (`CLEONA_VIDEO_ERR_BACKEND`: camera busy, codec refused, …).
  /// Deliberately not "camera unavailable" — the backend does not tell those
  /// apart. Wire: `VIDEO_OFF_REASON_START_FAILED`.
  startFailed,
}

/// What a peer last told us about **its own** video in a call (§10.6, V1.12).
///
/// Immutable on purpose. It is a report about the far side, never a lever on
/// the near side: holding one of these must not change what this device
/// captures or announces (I12). The one thing it changes is where our frames
/// go: none to a peer that reports `notSupported`, i.e. has no decoder
/// (owner S449 E-6, `CallService.peerVideoPathChanged`).
///
/// Lives here (not in `cleona_service.dart`) since S461 V-2: the desktop GUI
/// reads it through `ICleonaService`, and the IPC event
/// `peer_call_media_state` carries it as [toJson].
class PeerCallMediaState {
  const PeerCallMediaState({
    required this.callIdHex,
    required this.peerUserIdHex,
    required this.sendingVideo,
    required this.videoOffReason,
    required this.stateSeq,
    required this.receivedAt,
  });

  /// Call this state belongs to (hex of the 16-byte call id).
  final String callIdHex;

  /// The peer that announced it (hex of its 32-byte user id).
  final String peerUserIdHex;

  /// True while the peer says it is sending video.
  final bool sendingVideo;

  /// Only meaningful while [sendingVideo] is false;
  /// `CallVideoOffReason.unspecified` otherwise.
  final CallVideoOffReason videoOffReason;

  /// Monotonic per (call, peer). Kept so a caller can tell a fresh state from
  /// a repeat.
  final int stateSeq;

  final DateTime receivedAt;

  /// The reason travels by NAME: a value added later must not shift the
  /// meaning of an existing one (as [GroupPeerReach]).
  Map<String, dynamic> toJson() => {
        'callIdHex': callIdHex,
        'peerUserIdHex': peerUserIdHex,
        'sendingVideo': sendingVideo,
        'videoOffReason': videoOffReason.name,
        'stateSeq': stateSeq,
        'receivedAt': receivedAt.millisecondsSinceEpoch,
      };

  /// An unknown reason name (a newer daemon) reads as
  /// [CallVideoOffReason.unspecified] — never as a reason it did not say.
  factory PeerCallMediaState.fromJson(Map<String, dynamic> json) =>
      PeerCallMediaState(
        callIdHex: json['callIdHex'] as String? ?? '',
        peerUserIdHex: json['peerUserIdHex'] as String? ?? '',
        sendingVideo: json['sendingVideo'] as bool? ?? false,
        videoOffReason: CallVideoOffReason.values
                .asNameMap()[json['videoOffReason']] ??
            CallVideoOffReason.unspecified,
        stateSeq: json['stateSeq'] as int? ?? 0,
        receivedAt: DateTime.fromMillisecondsSinceEpoch(
            json['receivedAt'] as int? ?? 0),
      );

  @override
  String toString() => 'PeerCallMediaState(call=${callIdHex.length >= 8 ? callIdHex.substring(0, 8) : callIdHex}, '
      'peer=${peerUserIdHex.length >= 8 ? peerUserIdHex.substring(0, 8) : peerUserIdHex}, '
      'sendingVideo=$sendingVideo, reason=${videoOffReason.name}, seq=$stateSeq)';
}

/// Participant state in a group call.
enum ParticipantState { invited, ringing, joined, left, crashed }

/// How a fellow participant of a group call is heard (§17.7, D-69). The
/// display never names through whom a pair runs (D-69 F-4 = B).
///
/// Travels by NAME over the IPC, not by index: a value added later must
/// not shift the meaning of an existing one.
enum GroupPeerReach {
  /// Over the media pair with it, or over the tree (from 7).
  direct,

  /// Not decided yet: the media pair or its broker is still being found.
  pending,

  /// Through a broker, voice and video as wanted.
  brokered,

  /// Through a broker that cannot carry the pair's video — the voice stays
  /// ("No video with {name} — forwarding is at capacity").
  voiceOnly,

  /// No participant holds a media pair with both ("No common contact in
  /// the call").
  noCommonContact,

  /// Common contacts exist, but none can still carry the pair's voice
  /// ("No free forwarding to {name}").
  noFreeForwarding,
}

/// Why a 1:1 call ended, where the end has a reason the UI must name.
///
/// Travels by NAME over the IPC (`CallInfo.toJson`), not by index: a value
/// added later must not shift the meaning of an existing one.
enum CallEndReason {
  /// An ordinary end: somebody hung up, rejected, or the ringing ran out.
  unspecified,

  /// §17.4 loss detection: 10 s without valid media frames ended the session
  /// (UI: "connection lost", i18n key `call_connection_lost`).
  connectionLost,

  /// §17.2: no `RING_ACK` within 10 s — no device of the callee was reached
  /// (UI: "not reachable", i18n key `call_not_reachable`).
  notReachable,
}

/// Why a 1:1 call did not come about: Plane D carries no media (§17.3), the
/// user switched calls off for this contact (§17 principle, RL-7), or a
/// group call is still running on this identity (S425 N4-1).
///
/// Travels by NAME over the IPC (event `call_unavailable`), like
/// [CallEndReason].
enum CallUnavailableReason {
  /// The own switch "allow calls" is off for this contact (§17 principle,
  /// RL-7, D-69): no INVITE goes out (i18n key
  /// `call_unavailable_calls_not_allowed`).
  callsNotAllowed,

  /// No address pair carries, or this device has no Plane D at all — §17.3:
  /// "honestly, "no call"" (i18n key `call_unavailable_no_path`).
  noMediaPath,

  /// §17.3: "v4-only ↔ v6-only has no common pair — clear message "no common
  /// connection type"" (i18n key `call_unavailable_no_common_type`).
  noCommonConnectionType,

  /// A group call is still running on this identity, so `startCall` sends
  /// no INVITE (S425 N4-1: a group call whose peers vanished without a leave
  /// swallowed the 1:1 call silently). i18n key
  /// `call_unavailable_group_call_active`.
  ///
  /// An older GUI that does not know this name maps it to [noMediaPath]
  /// (`IpcClient`, event `call_unavailable`) — still "no call", never
  /// silence.
  groupCallActive,
}

/// Wire reason of a `CALL_REJECT` sent because the callee's Plane D carries
/// no media (`CallService.acceptCall`); the caller's UI names it like its
/// own [CallUnavailableReason.noMediaPath].
const String kCallRejectMediaUnavailable = 'media-unavailable';

/// Call information for IPC/UI.
class CallInfo {
  final String callId;
  final String peerNodeIdHex;
  final CallDirection direction;
  final bool isVideo;
  CallState state;
  final DateTime startedAt;
  int framesSent;
  int framesReceived;
  int videoFramesSent;
  int videoFramesReceived;

  /// Why the call ended; meaningful once [state] is [CallState.ended].
  final CallEndReason endReason;

  /// This device cannot capture audio right now — no microphone permission,
  /// no voice session, or a capture device that delivers nothing. It keeps
  /// sending silence on cadence, so the call stands, but the peer does not
  /// hear the user (UI: i18n key `call_microphone_unavailable`).
  final bool captureUnavailable;

  /// §17.2: an outgoing call stands at "reaching …" until the callee's first
  /// `RING_ACK` — [state] is `ringing` meanwhile (see `CallSession.reaching`).
  /// A daemon that does not send the field reads as `false`.
  final bool reaching;

  /// Why this device sends no video in this call (`CallSession
  /// .ownVideoOffReason`); null while it sends video or before the call
  /// reached it. [CallVideoOffReason.notSupported] means this device has no
  /// video path (§17.5: the desktop daemon) — the call screen then shows the
  /// voice-call layout. A daemon that does not send the field reads as null.
  final CallVideoOffReason? ownVideoOffReason;

  CallInfo({
    required this.callId,
    required this.peerNodeIdHex,
    required this.direction,
    this.isVideo = false,
    this.state = CallState.idle,
    DateTime? startedAt,
    this.framesSent = 0,
    this.framesReceived = 0,
    this.videoFramesSent = 0,
    this.videoFramesReceived = 0,
    this.endReason = CallEndReason.unspecified,
    this.captureUnavailable = false,
    this.reaching = false,
    this.ownVideoOffReason,
  }) : startedAt = startedAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {
        'callId': callId,
        'peerNodeIdHex': peerNodeIdHex,
        'direction': direction.index,
        'isVideo': isVideo,
        'state': state.index,
        'startedAt': startedAt.millisecondsSinceEpoch,
        'framesSent': framesSent,
        'framesReceived': framesReceived,
        'videoFramesSent': videoFramesSent,
        'videoFramesReceived': videoFramesReceived,
        'endReason': endReason.name,
        'captureUnavailable': captureUnavailable,
        'reaching': reaching,
        if (ownVideoOffReason != null)
          'ownVideoOffReason': ownVideoOffReason!.name,
      };

  static CallInfo fromJson(Map<String, dynamic> json) => CallInfo(
        callId: json['callId'] as String,
        peerNodeIdHex: json['peerNodeIdHex'] as String,
        direction: CallDirection.values[json['direction'] as int],
        isVideo: json['isVideo'] as bool? ?? false,
        state: CallState.values[json['state'] as int? ?? 0],
        startedAt: DateTime.fromMillisecondsSinceEpoch(
            json['startedAt'] as int? ?? 0),
        framesSent: json['framesSent'] as int? ?? 0,
        framesReceived: json['framesReceived'] as int? ?? 0,
        videoFramesSent: json['videoFramesSent'] as int? ?? 0,
        videoFramesReceived: json['videoFramesReceived'] as int? ?? 0,
        endReason: CallEndReason.values.asNameMap()[json['endReason']] ??
            CallEndReason.unspecified,
        captureUnavailable: json['captureUnavailable'] as bool? ?? false,
        reaching: json['reaching'] as bool? ?? false,
        // An unknown name (a newer daemon) reads as null: the screen keeps
        // the layout it would have chosen without the field.
        ownVideoOffReason: CallVideoOffReason.values
            .asNameMap()[json['ownVideoOffReason']],
      );
}

/// Group call participant info for IPC/UI.
class GroupCallParticipantInfo {
  final String nodeIdHex;
  final String displayName;
  final ParticipantState state;
  final bool isMuted;
  final double audioLevel;

  /// How this participant is heard (§17.7) — for its tile.
  final GroupPeerReach reach;

  /// This device's hearing of the participant (`peer_hearing.dart`): voice
  /// frames heard, frames that came a second time, tone of the signal.
  final int framesHeard;
  final int framesDuplicate;
  final double toneHz;

  /// M-G (§17.7, `group_video_meter.dart`): this participant's video as
  /// this device received it — frames begun, fragments, bytes. A reader
  /// takes two readings for a bitrate. Absent field (older daemon) = 0.
  final int videoFramesFrom;
  final int videoFragmentsFrom;
  final int videoBytesFrom;

  GroupCallParticipantInfo({
    required this.nodeIdHex,
    required this.displayName,
    required this.state,
    this.isMuted = false,
    this.audioLevel = 0.0,
    this.reach = GroupPeerReach.direct,
    this.framesHeard = 0,
    this.framesDuplicate = 0,
    this.toneHz = 0.0,
    this.videoFramesFrom = 0,
    this.videoFragmentsFrom = 0,
    this.videoBytesFrom = 0,
  });

  Map<String, dynamic> toJson() => {
        'nodeIdHex': nodeIdHex,
        'displayName': displayName,
        'state': state.index,
        'isMuted': isMuted,
        'audioLevel': audioLevel,
        'reach': reach.name,
        'framesHeard': framesHeard,
        'framesDuplicate': framesDuplicate,
        'toneHz': toneHz,
        'videoFramesFrom': videoFramesFrom,
        'videoFragmentsFrom': videoFragmentsFrom,
        'videoBytesFrom': videoBytesFrom,
      };

  static GroupCallParticipantInfo fromJson(Map<String, dynamic> json) =>
      GroupCallParticipantInfo(
        nodeIdHex: json['nodeIdHex'] as String,
        displayName: json['displayName'] as String? ?? '',
        state: ParticipantState.values[json['state'] as int? ?? 0],
        isMuted: json['isMuted'] as bool? ?? false,
        audioLevel: (json['audioLevel'] as num?)?.toDouble() ?? 0.0,
        reach: GroupPeerReach.values.firstWhere(
            (r) => r.name == json['reach'],
            orElse: () => GroupPeerReach.direct),
        framesHeard: json['framesHeard'] as int? ?? 0,
        framesDuplicate: json['framesDuplicate'] as int? ?? 0,
        toneHz: (json['toneHz'] as num?)?.toDouble() ?? 0.0,
        videoFramesFrom: json['videoFramesFrom'] as int? ?? 0,
        videoFragmentsFrom: json['videoFragmentsFrom'] as int? ?? 0,
        videoBytesFrom: json['videoBytesFrom'] as int? ?? 0,
      );
}

/// This device's place in the crystal of a group call (§17.7).
class GroupCallCrystalInfo {
  final String root;
  final String? parent;
  final List<String> children;

  /// Still asking for a place (a join is out and unanswered).
  final bool seeking;

  GroupCallCrystalInfo({
    required this.root,
    required this.parent,
    this.children = const [],
    this.seeking = false,
  });

  Map<String, dynamic> toJson() => {
        'root': root,
        'parent': parent,
        'children': children,
        'seeking': seeking,
      };

  static GroupCallCrystalInfo fromJson(Map<String, dynamic> json) =>
      GroupCallCrystalInfo(
        root: json['root'] as String? ?? '',
        parent: json['parent'] as String?,
        children: (json['children'] as List<dynamic>?)
                ?.map((c) => c as String)
                .toList() ??
            const [],
        seeking: json['seeking'] as bool? ?? false,
      );
}

/// Group call information for IPC/UI.
class GroupCallInfo {
  final String callId;
  final String groupIdHex;
  final String groupName;
  final String initiatorHex;
  final GroupCallState state;
  final DateTime startedAt;
  final List<GroupCallParticipantInfo> participants;
  final int totalFramesSent;
  final int totalFramesReceived;
  final int videoFramesSent;
  final int videoFramesReceived;

  /// M-G (§17.7, `group_video_meter.dart`): bytes of the own video frames
  /// handed to the network (own bitrate from two readings), and the video
  /// this device forwarded as a tree node or broker. Absent field = 0.
  final int videoBytesSent;
  final int videoFragmentsForwarded;
  final int videoBytesForwarded;

  /// §17.7: video is off for this call because more participants joined
  /// than video is offered for ([GroupCallSession.applyVideoCap]).
  final bool videoSwitchedOff;

  /// Whether this device can send its own video in this call: the process
  /// has a video path (§17.5 — the desktop daemon has none) and the call is
  /// within the video limit (§17.7). The UI offers the video button only
  /// then.
  final bool ownVideoAvailable;

  /// Whether this device sends its own video right now. Off at the start of
  /// every group call until the user taps the button (owner S442 E-22, G-2 a).
  final bool ownVideoSending;

  /// Voice library of this device's group mixer (`AudioMixer.backendLibrary`).
  final String audioBackend;

  /// This device has no usable voice session in this call
  /// ([GroupCallSession.captureUnavailable], S451 LG-3). A sender without
  /// the field reads as `false`.
  final bool captureUnavailable;

  /// This device's place in the crystal, `null` while the call is a mesh.
  final GroupCallCrystalInfo? crystal;

  GroupCallInfo({
    required this.callId,
    required this.groupIdHex,
    required this.groupName,
    required this.initiatorHex,
    required this.state,
    DateTime? startedAt,
    this.participants = const [],
    this.totalFramesSent = 0,
    this.totalFramesReceived = 0,
    this.videoFramesSent = 0,
    this.videoFramesReceived = 0,
    this.videoBytesSent = 0,
    this.videoFragmentsForwarded = 0,
    this.videoBytesForwarded = 0,
    this.videoSwitchedOff = false,
    this.ownVideoAvailable = false,
    this.ownVideoSending = false,
    this.audioBackend = '',
    this.captureUnavailable = false,
    this.crystal,
  }) : startedAt = startedAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {
        'callId': callId,
        'groupIdHex': groupIdHex,
        'groupName': groupName,
        'initiatorHex': initiatorHex,
        'state': state.index,
        'startedAt': startedAt.millisecondsSinceEpoch,
        'participants': participants.map((p) => p.toJson()).toList(),
        'totalFramesSent': totalFramesSent,
        'totalFramesReceived': totalFramesReceived,
        'videoFramesSent': videoFramesSent,
        'videoFramesReceived': videoFramesReceived,
        'videoBytesSent': videoBytesSent,
        'videoFragmentsForwarded': videoFragmentsForwarded,
        'videoBytesForwarded': videoBytesForwarded,
        'videoSwitchedOff': videoSwitchedOff,
        'ownVideoAvailable': ownVideoAvailable,
        'ownVideoSending': ownVideoSending,
        'audioBackend': audioBackend,
        'captureUnavailable': captureUnavailable,
        'crystal': crystal?.toJson(),
      };

  static GroupCallInfo fromJson(Map<String, dynamic> json) => GroupCallInfo(
        callId: json['callId'] as String,
        groupIdHex: json['groupIdHex'] as String,
        groupName: json['groupName'] as String? ?? '',
        initiatorHex: json['initiatorHex'] as String? ?? '',
        state: GroupCallState.values[json['state'] as int? ?? 0],
        startedAt: DateTime.fromMillisecondsSinceEpoch(
            json['startedAt'] as int? ?? 0),
        participants: (json['participants'] as List<dynamic>?)
                ?.map((p) => GroupCallParticipantInfo.fromJson(
                    p as Map<String, dynamic>))
                .toList() ??
            [],
        totalFramesSent: json['totalFramesSent'] as int? ?? 0,
        totalFramesReceived: json['totalFramesReceived'] as int? ?? 0,
        videoFramesSent: json['videoFramesSent'] as int? ?? 0,
        videoFramesReceived: json['videoFramesReceived'] as int? ?? 0,
        videoBytesSent: json['videoBytesSent'] as int? ?? 0,
        videoFragmentsForwarded:
            json['videoFragmentsForwarded'] as int? ?? 0,
        videoBytesForwarded: json['videoBytesForwarded'] as int? ?? 0,
        videoSwitchedOff: json['videoSwitchedOff'] as bool? ?? false,
        ownVideoAvailable: json['ownVideoAvailable'] as bool? ?? false,
        ownVideoSending: json['ownVideoSending'] as bool? ?? false,
        audioBackend: json['audioBackend'] as String? ?? '',
        captureUnavailable: json['captureUnavailable'] as bool? ?? false,
        crystal: json['crystal'] is Map<String, dynamic>
            ? GroupCallCrystalInfo.fromJson(
                json['crystal'] as Map<String, dynamic>)
            : null,
      );
}

/// UI-facing message representation.
String? _rebasedFilePath(String? path) =>
    path == null ? null : AppPaths.rebaseProfilePath(path);

class UiMessage {
  String id;
  final String conversationId;
  String senderNodeIdHex;
  String text;

  /// The position in the conversation (display, store order). Set once at
  /// creation; moved only by §9.4 "Nothing overtakes a file" (S398-W5): a
  /// message that waited behind a file is placed just after it at the
  /// recipient (`_fileOrderPlace`), by at most what that takes.
  DateTime timestamp;
  final UiMessageType type;
  MessageStatus _status;
  final bool isOutgoing;

  /// The delivery state (§9.1).
  MessageStatus get status => _status;

  /// Every change of the state goes through here, so that no route on which
  /// an own message leaves can miss the start of its expiry deadline: the
  /// first time an own message is seen as sent — `inTransit`, or `delivered`
  /// where the receipt is the first thing known of it — [sentAt] is set.
  ///
  /// For the same reason this is the one place where an own message becomes
  /// `delivered` for the first time (§25.4 "Delivery latency"): the moment
  /// it became `in transit` ([sentAt] BEFORE this change) is noted for
  /// [takeDeliveredFrom]. `delivered` is terminal
  /// ([MessageStatus.canTransitionTo]), so a later receipt for the same
  /// message notes nothing a second time; a message whose first known state
  /// is `delivered` has no `in transit` moment and notes `null`.
  set status(MessageStatus next) {
    if (isOutgoing &&
        next == MessageStatus.delivered &&
        _status != MessageStatus.delivered) {
      _deliveredFrom = sentAt;
    }
    _status = next;
    if (isOutgoing && sentAt == null && _hasLeft(next)) {
      sentAt = DateTime.now();
    }
  }

  /// The `in transit` moment noted when this own message became `delivered`
  /// in this run, not yet taken. Memory only: a message read from the store
  /// as `delivered` was counted when it got there.
  DateTime? _deliveredFrom;

  /// Hands out the moment noted by the [status] setter once and forgets it
  /// — the latency sample of §25.4 (`in transit` → `delivered`). The
  /// service takes it where every change of a message goes into the store
  /// (`persistMessage`, §21.4.1). `null`: no first `delivered` since the
  /// last call, or no `in transit` moment known.
  DateTime? takeDeliveredFrom() {
    final from = _deliveredFrom;
    _deliveredFrom = null;
    return from;
  }

  /// §9.1: `in transit` is "sent, no acknowledgement yet", `delivered` is
  /// acknowledged. `resting` has not left, and `failed` alone says nothing
  /// about whether it ever did.
  static bool _hasLeft(MessageStatus s) =>
      s == MessageStatus.inTransit || s == MessageStatus.delivered;
  String? filePath;
  DateTime? editedAt;

  /// Only ever read: a row an earlier build left in the store, emptied and
  /// flagged. `ensureLoaded` turns it into a mark outside the conversation
  /// (`cleona_service_deletion_marks.dart`); no conversation carries a
  /// flagged message.
  bool isDeleted;
  // Media fields
  String? mimeType;
  int? fileSize;
  String? filename;
  String? thumbnailBase64;
  MediaDownloadState mediaState;
  /// INCOMING: when this message was READ here — the anchor of the per-chat
  /// expiry deadline of a recipient's copy (§21.5.3: "on a recipient's
  /// device it starts when the message is READ there"). `null` means
  /// unread: no deadline runs.
  ///
  /// Set when the user opens the conversation (`markConversationRead`),
  /// when the message arrives while the conversation is open in the
  /// foreground, or when an own device reports the read. An own message
  /// carries none: its deadline hinges on nothing the recipient reports
  /// ([sentAt]).
  DateTime? readAt;

  /// OUTGOING: when this message was SENT — the anchor of the per-chat
  /// expiry deadline of the sender's copy (§21.5.3: "on the sender's
  /// devices it starts when the message is sent"). `null` means it has not
  /// left: no deadline runs ("A message that has not left does not
  /// expire") — a `resting` message, and one closed as `failed` without
  /// ever having left.
  ///
  /// Set by the [status] setter the first time the message is seen as sent
  /// on this device. The copy mirrored from another own device (§14.2,
  /// `MESSAGE_SENT`) takes the time stamp of its content — the same moment
  /// on every own device, not the arrival of the mirror. A row stored
  /// before this field existed, already sent, takes its [timestamp]: the
  /// only moment the row knows.
  DateTime? sentAt;

  /// The expiry deadline that applied to this message when it entered the
  /// conversation, in ms after [readAt] (incoming) or [sentAt] (outgoing)
  /// (§21.5.3: "Changes affect only future messages — existing ones keep
  /// their original deadline").
  ///
  /// `0` = recorded, no deadline. `null` = a row written before the
  /// deadline was kept per message; the expiry sweep records the
  /// conversation's deadline for it the first time it sees it.
  int? expiryMs;

  /// OUTGOING: the recipient's read receipt has arrived
  /// (`_handleReadReceipt`). Colours the two ticks, does not change the
  /// delivery state.
  ///
  /// **Why a field and not a state (S390, finding B-4).** §9.1 lists
  /// four DELIVERY states; a read mark is a different fact
  /// (§21.5.4, switchable per chat) and does not belong in the same
  /// enumeration. As a fifth enum value it was moreover TERMINAL and
  /// overwrote `delivered` — the proof of §9.2 was lost in the
  /// process.
  bool readByRecipient;

  /// INCOMING: the own read receipt for this message has already
  /// gone out (`markConversationRead`) — or the message was read while
  /// read receipts were off or the delivery status withheld, and is settled:
  /// it never gets a read receipt afterwards (§21.5.5 STO-4).
  ///
  /// Pure flag against double sending — it spares exactly what §1.2
  /// forbids: the same packet a second time without cause. Until S390
  /// it stood as `MessageStatus.read` in the state scale of an
  /// INCOMING message whose state is never displayed
  /// (`chat_screen.dart`: marks only for `isOutgoing`).
  bool readReceiptSent;
  // ── Archive state (§21.6) ───────────────────────────────────────────
  //
  // S392/B3. Four fields, and they are a PROJECTION, not a state: the
  // leading stock is the archive index in `ArchiveManager`
  // (`archive_manager.dart`, area `archive_entries` of the store). They are
  // filled immediately before the message reaches the UI process
  // (`ArchiveManager.applyArchiveView`), and `messageExtraForStore`
  // strips them out again — a second, ageing copy of the same
  // fact in the message store would be exactly the contradiction that a
  // user experienced as "placeholder for a file that is still there".
  //
  // Why they have to cross the boundary at all: on Linux, Windows and
  // macOS service and UI run in two processes (§22.6). The
  // drawing path in the conversation cannot ask `ArchiveManager`; without
  // these four fields it sees only a message whose file is missing, and
  // shows "not yet downloaded" — a false statement.

  /// The tier as wire value: `original` · `thumbnail` · `mini` ·
  /// `metadataOnly` (the names of `ArchiveTier`, to be read back with
  /// `archiveTierFromWire` in `archive_config.dart`).
  ///
  /// `null` means "there is no archive entry for this message" and
  /// is NOT the same as `original`: `original` means offloaded and
  /// still on the device (pinned, or the first deadline has not yet
  /// expired).
  ///
  /// A `String` and not an enum, so that `service_types.dart` need not point to
  /// `archive_config.dart` — that already points here
  /// (`show Conversation`), and an import cycle would be the price for nothing.
  String? archiveTier;

  /// Where the original lies on the share (`smb:///Chat/2026-09/<hash>.jpg`).
  /// Carries the retrieval path for B4 and the hint text "is in the archive".
  String? archiveShareUrl;

  /// When it was offloaded. §21.6 explicitly names the date as part
  /// of what tier 4 still shows ("a metadata reference (date, size,
  /// type icon)").
  DateTime? archivedAt;

  /// The mini image (~2–5 KB, 64 px) as base64, on tiers 2 and 3.
  ///
  /// Made by `ArchiveThumbnails` when the original leaves the device
  /// (`ArchiveManager._releaseOriginal`, S407-VORSCHAU) and stamped by
  /// `applyArchiveView`. The tier-2 preview (up to 50 KB) does NOT travel
  /// here — a snapshot carries every loaded message; the tile fetches it
  /// on demand (`ArchiveManager.previewOf`). Empty for media without a still
  /// image (video) and on tier 4. No consumer may conclude "no archive" from
  /// `null` — that is what [archiveTier] is for.
  String? archiveMiniBase64;

  /// Display name of original sender if this message was forwarded.
  String? forwardedFrom;
  // Voice transcription (source-side or local fallback)
  String? transcriptText;
  String? transcriptLanguage;
  double? transcriptConfidence;
  // Reply/Quote
  String? replyToMessageId;
  String? replyToText;
  String? replyToSender;
  // Link Preview (Sender-Side)
  String? linkPreviewUrl;
  String? linkPreviewTitle;
  String? linkPreviewDescription;
  String? linkPreviewSiteName;
  String? linkPreviewThumbnailBase64; // JPEG base64, max 64KB
  // Poll (§24): pollId set on chat cards rendered from POLL_CREATE.
  String? pollId;
  // Calendar (§18.1/§18.2, S367 3.6): eventId set on chat cards rendered
  // from CALENDAR_INVITE/CALENDAR_UPDATE, mirroring pollId above.
  String? calendarEventId;
  // GM-2 (§9.1.4): true when sender's membership hash differs at same/lower epoch
  bool membershipMismatch;

  /// §16.2.3/§16.2.5 (S407 channel step 2): an own post served on the shared
  /// key — its state is that of its placing with the keepers (`resting`
  /// until two acknowledged, then `in transit`, final); legs to members on
  /// pairwise legs do not enter it.
  bool sharedKey;

  /// Why this file failed (§9.4 "Reasons", S398-W1): on an outgoing message
  /// with `failed`, on an incoming one with `mediaState == failed`. `null`
  /// otherwise.
  FailureReason? failureReason;

  /// The detail of [failureReason]: "x/y" stripes for `incomplete`, the
  /// sender's own reason (a wire name) for `senderGaveUp`.
  String? failureDetail;

  /// S437 N-10, incoming file only: its collection failed a second time —
  /// after the one request the recipient made by itself — and the sender
  /// may still hold it; the bubble offers "request again", and each tap
  /// sends exactly one request (`cleona_service_image_again.dart`). `false`
  /// otherwise, and again as soon as the file is collected or failed for
  /// good.
  bool requestAgain;

  /// §9.4 "Nothing overtakes a file" (S398-W5), incoming only: this message
  /// waited at the sender behind the file whose identifier starts with these
  /// 16 hex digits (8 B); it is shown after that file. `null` otherwise.
  String? afterFile;

  /// §16.2 "A group post carries one post identifier": the 16 bytes (32 hex
  /// digits) the author drew for this group post — the same at the author
  /// and at every member, while [id] is the display identifier at the author
  /// and the identifier of the own leg at a member. A reaction, a quote and
  /// a read mark name it. `null` for everything that is not a group post and
  /// for a group post that came without one; such a message is referred to
  /// by [id].
  String? postId;

  /// The identifier a reaction, a quote or a read mark names for this
  /// message on the wire: the post identifier of a group post, [id]
  /// otherwise.
  String get referenceId => postId ?? id;

  /// Whether a reference [idHex] that came over the wire means this message:
  /// the identifier it is kept under, or its post identifier (§16.2).
  bool isReferredToBy(String idHex) => id == idHex || postId == idHex;

  /// Emoji reactions: emoji → set of senderNodeIdHex.
  /// Example: {"👍": {"aabb...", "ccdd..."}, "❤️": {"aabb..."}}
  Map<String, Set<String>> reactions = {};

  /// §16.2.4, at a subscriber or an admin of a private channel: the newest
  /// totals the owner sent for this post — emoji → count, no identity —, or
  /// `null` while none came. [reactions] holds only the own reaction there;
  /// the owner counts from [reactions] itself and keeps this `null`.
  Map<String, int>? reactionTotals;

  /// The owner's clock in the content of [reactionTotals] (ms).
  int reactionTotalsAtMs = 0;

  /// When this device last changed its own reaction on this post (ms) — set
  /// only in a private channel it does not own.
  int ownReactionAtMs = 0;

  /// The own reaction the newest [reactionTotals] already contain: the own
  /// choice when totals newer than it arrived (`null`: none).
  String? ownReactionCounted;

  /// What the reaction chips show (§16.2.4, §21.5.1): emoji → count, never a
  /// name. Without totals the persons in [reactions] are counted. With totals
  /// these are the base, and an own choice newer than them replaces the own
  /// reaction they contain, until totals newer than it arrive.
  Map<String, int> reactionCounts(String ownHex) {
    final totals = reactionTotals;
    if (totals == null) {
      return {
        for (final e in reactions.entries)
          if (e.value.isNotEmpty) e.key: e.value.length,
      };
    }
    final counts = Map<String, int>.of(totals);
    // Totals not newer than the own change do not contain it yet (§16.2.4).
    if (ownReactionAtMs != 0 && ownReactionAtMs >= reactionTotalsAtMs) {
      final counted = ownReactionCounted;
      if (counted != null && (counts[counted] ?? 0) > 0) {
        counts[counted] = counts[counted]! - 1;
      }
      for (final e in reactions.entries) {
        if (e.value.contains(ownHex)) counts[e.key] = (counts[e.key] ?? 0) + 1;
      }
    }
    counts.removeWhere((_, n) => n <= 0);
    return counts;
  }

  /// §5.8/§14.7.4 fan-out delivery tracking: recipientUserIdHex → the wire
  /// messageId that carried this message to that recipient.
  ///
  /// A 1:1 message reuses `id` as its wire messageId, so the receipt matches
  /// on `id` alone and this map stays empty. A group message has one leg per
  /// member, and each leg needs its OWN wire id: `AckTracker._pending` is
  /// keyed by messageId alone, so reusing one id across N members would make
  /// each `trackSend` evict the previous member's pending entry (timer +
  /// completer) and break RUDP-Light route-failure detection for everyone
  /// but the last member. Empty for non-fan-out messages.
  Map<String, String> fanoutLegs = {};

  /// Recipients whose DELIVERY_RECEIPT arrived (subset of `fanoutLegs` keys).
  Set<String> deliveredBy = {};

  /// Recipients whose receipt carried `withholdDeliveryStatus` (§14.7.4).
  /// Their leg must never contribute to a visible `delivered`, otherwise the
  /// aggregate symbol would reveal exactly what they chose to withhold.
  Set<String> withheldBy = {};

  /// Recipients whose leg FAILED — no rung carried it (§9.1): no contact and
  /// no group pair (`_groupLegWithoutWay`), or closed after 14 days without
  /// a way (§9.3). Kept by the leg aggregate (`_applyOutgoingLegStatus`)
  /// from what the delivery layer knows, in the store so that it outlives
  /// the run that knew it (the delivery layer keeps that in memory). It is
  /// what "retry" sends again in a group or channel — to these members
  /// only, under the leg's own identifier (owner decision 30.10.2026, S410
  /// "B"). A leg not known in this run keeps its entry.
  Set<String> legFailedBy = {};

  /// §14.7.4: aggregate over all fan-out legs — `true` only when every leg is
  /// confirmed AND every recipient discloses. Callers must not upgrade the
  /// status to `delivered` unless this holds.
  bool get isFullyDelivered =>
      fanoutLegs.isNotEmpty &&
      withheldBy.isEmpty &&
      deliveredBy.length >= fanoutLegs.length;

  UiMessage({
    required this.id,
    required this.conversationId,
    required this.senderNodeIdHex,
    required this.text,
    required this.timestamp,
    required this.type,
    MessageStatus status = MessageStatus.resting,
    required this.isOutgoing,
    DateTime? sentAt,
    this.filePath,
    this.editedAt,
    this.isDeleted = false,
    this.mimeType,
    this.fileSize,
    this.filename,
    this.thumbnailBase64,
    this.mediaState = MediaDownloadState.none,
    this.readAt,
    this.expiryMs,
    this.readByRecipient = false,
    this.readReceiptSent = false,
    this.archiveTier,
    this.archiveShareUrl,
    this.archivedAt,
    this.archiveMiniBase64,
    this.forwardedFrom,
    this.transcriptText,
    this.transcriptLanguage,
    this.transcriptConfidence,
    this.replyToMessageId,
    this.replyToText,
    this.replyToSender,
    this.linkPreviewUrl,
    this.linkPreviewTitle,
    this.linkPreviewDescription,
    this.linkPreviewSiteName,
    this.linkPreviewThumbnailBase64,
    this.pollId,
    this.calendarEventId,
    this.membershipMismatch = false,
    this.sharedKey = false,
    this.failureReason,
    this.failureDetail,
    this.requestAgain = false,
    this.afterFile,
    this.postId,
    Map<String, Set<String>>? reactions,
    Map<String, String>? fanoutLegs,
    Set<String>? deliveredBy,
    Set<String>? withheldBy,
    Set<String>? legFailedBy,
  })  : _status = status,
        sentAt = sentAt ??
            (isOutgoing && _hasLeft(status) ? timestamp : null),
        reactions = reactions ?? {},
        fanoutLegs = fanoutLegs ?? {},
        deliveredBy = deliveredBy ?? {},
        withheldBy = withheldBy ?? {},
        legFailedBy = legFailedBy ?? {};

  bool get hasLinkPreview =>
      linkPreviewUrl != null && linkPreviewUrl!.isNotEmpty;

  bool get isMedia => mimeType != null && mimeType!.isNotEmpty;
  bool get isImage => mimeType?.startsWith('image/') ?? false;
  bool get isVideo => mimeType?.startsWith('video/') ?? false;
  bool get isAudio => mimeType?.startsWith('audio/') ?? false;
  bool get isVoiceMessage => mimeType == 'audio/opus' || mimeType == 'audio/ogg' || (filename?.startsWith('voice_') ?? false);

  Map<String, dynamic> toJson() => {
        'id': id,
        'conversationId': conversationId,
        'sender': senderNodeIdHex,
        'text': text,
        'timestamp': timestamp.millisecondsSinceEpoch,
        'type': type.wireValue,
        'status': status.wireName,
        'isOutgoing': isOutgoing,
        'filePath': filePath,
        if (editedAt != null) 'editedAt': editedAt!.millisecondsSinceEpoch,
        if (readAt != null) 'readAt': readAt!.millisecondsSinceEpoch,
        if (sentAt != null) 'sentAt': sentAt!.millisecondsSinceEpoch,
        if (expiryMs != null) 'expiryMs': expiryMs,
        if (readByRecipient) 'readByRecipient': true,
        if (readReceiptSent) 'readReceiptSent': true,
        if (isDeleted) 'isDeleted': true,
        if (mimeType != null) 'mimeType': mimeType,
        if (fileSize != null) 'fileSize': fileSize,
        if (filename != null) 'filename': filename,
        if (thumbnailBase64 != null) 'thumbnailBase64': thumbnailBase64,
        if (mediaState != MediaDownloadState.none) 'mediaState': mediaState.wireName,
        // §21.6/S392-B3 — projection, see field comment. It travels over
        // IPC and is stripped again by `messageExtraForStore` before
        // the message goes into the store.
        if (archiveTier != null) 'archiveTier': archiveTier,
        if (archiveShareUrl != null) 'archiveShareUrl': archiveShareUrl,
        if (archivedAt != null) 'archivedAt': archivedAt!.millisecondsSinceEpoch,
        if (archiveMiniBase64 != null) 'archiveMiniBase64': archiveMiniBase64,
        if (forwardedFrom != null) 'forwardedFrom': forwardedFrom,
        if (transcriptText != null) 'transcriptText': transcriptText,
        if (transcriptLanguage != null) 'transcriptLanguage': transcriptLanguage,
        if (transcriptConfidence != null) 'transcriptConfidence': transcriptConfidence,
        if (replyToMessageId != null) 'replyToMessageId': replyToMessageId,
        if (replyToText != null) 'replyToText': replyToText,
        if (replyToSender != null) 'replyToSender': replyToSender,
        if (linkPreviewUrl != null) 'linkPreviewUrl': linkPreviewUrl,
        if (linkPreviewTitle != null) 'linkPreviewTitle': linkPreviewTitle,
        if (linkPreviewDescription != null) 'linkPreviewDescription': linkPreviewDescription,
        if (linkPreviewSiteName != null) 'linkPreviewSiteName': linkPreviewSiteName,
        if (linkPreviewThumbnailBase64 != null) 'linkPreviewThumbnailBase64': linkPreviewThumbnailBase64,
        if (pollId != null) 'pollId': pollId,
        if (calendarEventId != null) 'calendarEventId': calendarEventId,
        if (reactions.isNotEmpty)
          'reactions': reactions.map((emoji, senders) => MapEntry(emoji, senders.toList())),
        if (reactionTotals != null) 'reactionTotals': reactionTotals,
        if (reactionTotalsAtMs != 0) 'reactionTotalsAt': reactionTotalsAtMs,
        if (ownReactionAtMs != 0) 'ownReactionAt': ownReactionAtMs,
        if (ownReactionCounted != null) 'ownReactionCounted': ownReactionCounted,
        // GM-2 (§9.1.4). Missing here AND in `fromJson` since the field
        // exists — the warning on a group message with a
        // deviating membership hash silently vanished on every restart,
        // and the message afterwards looked unsuspicious.
        // The loss is OLDER than the store (the JSON form used
        // the same method); it was noticed during the round-trip comparison for S366.
        if (membershipMismatch) 'membershipMismatch': true,
        if (sharedKey) 'sharedKey': true,
        if (failureReason != null) 'failureReason': failureReason!.wireName,
        if (failureDetail != null) 'failureDetail': failureDetail,
        if (requestAgain) 'requestAgain': true,
        if (afterFile != null) 'afterFile': afterFile,
        if (postId != null) 'postId': postId,
        if (fanoutLegs.isNotEmpty) 'fanoutLegs': fanoutLegs,
        if (deliveredBy.isNotEmpty) 'deliveredBy': deliveredBy.toList(),
        if (withheldBy.isNotEmpty) 'withheldBy': withheldBy.toList(),
        if (legFailedBy.isNotEmpty) 'legFailedBy': legFailedBy.toList(),
      };

  static UiMessage fromJson(Map<String, dynamic> json) => _fromJson(json)
    ..reactionTotals = (json['reactionTotals'] as Map<String, dynamic>?)
        ?.map((k, v) => MapEntry(k, (v as num).toInt()))
    ..reactionTotalsAtMs = (json['reactionTotalsAt'] as num?)?.toInt() ?? 0
    ..ownReactionAtMs = (json['ownReactionAt'] as num?)?.toInt() ?? 0
    ..ownReactionCounted = json['ownReactionCounted'] as String?;

  static UiMessage _fromJson(Map<String, dynamic> json) => UiMessage(
        id: json['id'] as String,
        conversationId: json['conversationId'] as String,
        senderNodeIdHex: json['sender'] as String? ?? '',
        text: json['text'] as String? ?? '',
        timestamp: DateTime.fromMillisecondsSinceEpoch(json['timestamp'] as int),
        type: UiMessageType.fromInt(json['type'] as int),
        // AP-4: the fallback depends on the side (§5.1b point 1). `isOutgoing`
        // is available right next to it and is therefore read here
        // instead of being pulled from the map twice.
        status: MessageStatus.fromWire(json['status'],
            isOutgoing: json['isOutgoing'] as bool),
        isOutgoing: json['isOutgoing'] as bool,
        membershipMismatch: json['membershipMismatch'] as bool? ?? false,
        sharedKey: json['sharedKey'] as bool? ?? false,
        failureReason: FailureReason.fromWire(json['failureReason']),
        failureDetail: json['failureDetail'] as String?,
        requestAgain: json['requestAgain'] as bool? ?? false,
        afterFile: json['afterFile'] as String?,
        postId: json['postId'] as String?,
        filePath: _rebasedFilePath(json['filePath'] as String?),
        editedAt: json['editedAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['editedAt'] as int)
            : null,
        readAt: json['readAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['readAt'] as int)
            : null,
        sentAt: json['sentAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['sentAt'] as int)
            : null,
        expiryMs: json['expiryMs'] as int?,
        // S390: the read mark has changed its carrier (finding B-4).
        // A record that THIS store formerly wrote with `status: 'read'`
        // still carries it there — and it is read,
        // otherwise it costs network traffic: `markConversationRead` sends
        // a read receipt for every incoming message without the flag,
        // i.e. on the next opening again for the WHOLE history
        // (work rule #5, §1.2). Side-dependent, because the same value
        // denoted two different facts on the two sides.
        readByRecipient: json['readByRecipient'] as bool? ??
            ((json['isOutgoing'] as bool) && json['status'] == 'read'),
        readReceiptSent: json['readReceiptSent'] as bool? ??
            (!(json['isOutgoing'] as bool) && json['status'] == 'read'),
        isDeleted: json['isDeleted'] as bool? ?? false,
        mimeType: json['mimeType'] as String?,
        fileSize: json['fileSize'] as int?,
        filename: json['filename'] as String?,
        thumbnailBase64: json['thumbnailBase64'] as String?,
        mediaState: MediaDownloadState.fromWire(json['mediaState']),
        archiveTier: json['archiveTier'] as String?,
        archiveShareUrl: json['archiveShareUrl'] as String?,
        archivedAt: json['archivedAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['archivedAt'] as int)
            : null,
        archiveMiniBase64: json['archiveMiniBase64'] as String?,
        forwardedFrom: json['forwardedFrom'] as String?,
        transcriptText: json['transcriptText'] as String?,
        transcriptLanguage: json['transcriptLanguage'] as String?,
        transcriptConfidence: (json['transcriptConfidence'] as num?)?.toDouble(),
        replyToMessageId: json['replyToMessageId'] as String?,
        replyToText: json['replyToText'] as String?,
        replyToSender: json['replyToSender'] as String?,
        linkPreviewUrl: json['linkPreviewUrl'] as String?,
        linkPreviewTitle: json['linkPreviewTitle'] as String?,
        linkPreviewDescription: json['linkPreviewDescription'] as String?,
        linkPreviewSiteName: json['linkPreviewSiteName'] as String?,
        linkPreviewThumbnailBase64: json['linkPreviewThumbnailBase64'] as String?,
        pollId: json['pollId'] as String?,
        calendarEventId: json['calendarEventId'] as String?,
        reactions: _parseReactions(json['reactions']),
        fanoutLegs: (json['fanoutLegs'] as Map<String, dynamic>?)
            ?.map((k, v) => MapEntry(k, v as String)),
        deliveredBy: _parseHexSet(json['deliveredBy']),
        withheldBy: _parseHexSet(json['withheldBy']),
        legFailedBy: _parseHexSet(json['legFailedBy']),
      );

  static Set<String>? _parseHexSet(dynamic raw) =>
      raw == null ? null : (raw as List<dynamic>).map((e) => e as String).toSet();

  static Map<String, Set<String>> _parseReactions(dynamic raw) {
    if (raw == null) return {};
    final map = raw as Map<String, dynamic>;
    return map.map((emoji, senders) =>
        MapEntry(emoji, (senders as List<dynamic>).map((s) => s as String).toSet()));
  }
}

/// Global media download settings (auto-download thresholds + download directory).
class MediaSettings {
  /// Max auto-download size per media type (bytes). 0 = never auto-download.
  int maxAutoDownloadImage;
  int maxAutoDownloadVideo;
  int maxAutoDownloadFile;
  int maxAutoDownloadVoice;

  /// Whether to auto-download on mobile data (default: false = WiFi only).
  bool autoDownloadOnMobile;

  /// "Images without size limit" (§9.4): lifts [maxAutoDownloadImage] and
  /// nothing else. With that limit at 0 no image loads by itself.
  bool imagesWithoutLimit;

  /// Custom download directory (null = platform default: ~/Downloads).
  String? downloadDirectory;

  MediaSettings({
    this.maxAutoDownloadImage = 10 * 1024 * 1024,   // 10 MB
    this.maxAutoDownloadVideo = 50 * 1024 * 1024,   // 50 MB
    this.maxAutoDownloadFile = 25 * 1024 * 1024,    // 25 MB
    this.maxAutoDownloadVoice = 5 * 1024 * 1024,    // 5 MB
    this.autoDownloadOnMobile = false,
    this.imagesWithoutLimit = false,
    this.downloadDirectory,
  });

  /// Whether a media file is fetched by itself (§9.4 "Automatic loading"):
  /// within the threshold of its type — an image also above it while
  /// [imagesWithoutLimit] is on —, and over a metered connection (§5.3) only
  /// while [autoDownloadOnMobile] is on, except an image below 256 KB.
  bool shouldAutoDownload(String? mimeType, int fileSize,
      {required bool metered}) {
    final threshold = _thresholdForMime(mimeType);
    if (threshold <= 0) return false;
    final image = mimeType?.startsWith('image/') ?? false;
    if (image && fileSize < kInlineLimit) return true;
    if (metered && !autoDownloadOnMobile) return false;
    return fileSize <= threshold || (image && imagesWithoutLimit);
  }

  /// What applies in a chat with the deviations [chat]: what the chat does
  /// not set follows these settings of the device (§9.4).
  MediaSettings forChat(ChatAutoLoad? chat) => chat == null
      ? this
      : MediaSettings(
          maxAutoDownloadImage: chat.maxImage ?? maxAutoDownloadImage,
          maxAutoDownloadVideo: chat.maxVideo ?? maxAutoDownloadVideo,
          maxAutoDownloadFile: chat.maxFile ?? maxAutoDownloadFile,
          maxAutoDownloadVoice: chat.maxVoice ?? maxAutoDownloadVoice,
          autoDownloadOnMobile: chat.onMobile ?? autoDownloadOnMobile,
          imagesWithoutLimit: chat.imagesWithoutLimit ?? imagesWithoutLimit,
          downloadDirectory: downloadDirectory,
        );

  int _thresholdForMime(String? mimeType) {
    if (mimeType == null) return maxAutoDownloadFile;
    if (mimeType.startsWith('image/')) return maxAutoDownloadImage;
    if (mimeType.startsWith('video/')) return maxAutoDownloadVideo;
    if (mimeType.startsWith('audio/')) return maxAutoDownloadVoice;
    return maxAutoDownloadFile;
  }

  Map<String, dynamic> toJson() => {
        'maxAutoDownloadImage': maxAutoDownloadImage,
        'maxAutoDownloadVideo': maxAutoDownloadVideo,
        'maxAutoDownloadFile': maxAutoDownloadFile,
        'maxAutoDownloadVoice': maxAutoDownloadVoice,
        'autoDownloadOnMobile': autoDownloadOnMobile,
        if (imagesWithoutLimit) 'imagesWithoutLimit': true,
        if (downloadDirectory != null) 'downloadDirectory': downloadDirectory,
      };

  static MediaSettings fromJson(Map<String, dynamic> json) => MediaSettings(
        maxAutoDownloadImage: json['maxAutoDownloadImage'] as int? ?? 10 * 1024 * 1024,
        maxAutoDownloadVideo: json['maxAutoDownloadVideo'] as int? ?? 50 * 1024 * 1024,
        maxAutoDownloadFile: json['maxAutoDownloadFile'] as int? ?? 25 * 1024 * 1024,
        maxAutoDownloadVoice: json['maxAutoDownloadVoice'] as int? ?? 5 * 1024 * 1024,
        autoDownloadOnMobile: json['autoDownloadOnMobile'] as bool? ?? false,
        imagesWithoutLimit: json['imagesWithoutLimit'] as bool? ?? false,
        downloadDirectory: json['downloadDirectory'] as String?,
      );
}

/// What one chat, group or channel sets differently from the device for
/// automatic loading (§9.4). `null` in a field: as in the device settings
/// ([MediaSettings.forChat]). Local to this device and never sent — not a
/// part of [ChatConfig], which is negotiated (§21.5.4).
class ChatAutoLoad {
  /// Size limits in bytes; 0 = never by itself.
  int? maxImage;
  int? maxVideo;
  int? maxFile;
  int? maxVoice;
  bool? onMobile;
  bool? imagesWithoutLimit;

  ChatAutoLoad({
    this.maxImage,
    this.maxVideo,
    this.maxFile,
    this.maxVoice,
    this.onMobile,
    this.imagesWithoutLimit,
  });

  /// Whether the chat deviates in nothing.
  bool get isEmpty => toJson().isEmpty;

  Map<String, dynamic> toJson() => {
        'maxImage': ?maxImage,
        'maxVideo': ?maxVideo,
        'maxFile': ?maxFile,
        'maxVoice': ?maxVoice,
        'onMobile': ?onMobile,
        'imagesWithoutLimit': ?imagesWithoutLimit,
      };

  static ChatAutoLoad fromJson(Map<String, dynamic> json) => ChatAutoLoad(
        maxImage: json['maxImage'] as int?,
        maxVideo: json['maxVideo'] as int?,
        maxFile: json['maxFile'] as int?,
        maxVoice: json['maxVoice'] as int?,
        onMobile: json['onMobile'] as bool?,
        imagesWithoutLimit: json['imagesWithoutLimit'] as bool?,
      );
}

/// Per-chat configuration (policies).
class ChatConfig {
  bool allowDownloads;
  bool allowForwarding;
  int? expiryDurationMs; // null = no expiry
  int? editWindowMs; // null = default (1h), 0 = disabled
  bool readReceipts;
  bool typingIndicators;

  /// §16.2.2: a group in announcement mode — only the owner and the admins
  /// post; members read and react. Groups only; set by the owner or an admin.
  bool announcementOnly;

  ChatConfig({
    this.allowDownloads = true,
    this.allowForwarding = true,
    this.expiryDurationMs,
    this.editWindowMs,
    this.readReceipts = true,
    this.typingIndicators = true,
    this.announcementOnly = false,
  });

  Map<String, dynamic> toJson() => {
        'allowDownloads': allowDownloads,
        'allowForwarding': allowForwarding,
        if (expiryDurationMs != null) 'expiryDurationMs': expiryDurationMs,
        if (editWindowMs != null) 'editWindowMs': editWindowMs,
        'readReceipts': readReceipts,
        'typingIndicators': typingIndicators,
        if (announcementOnly) 'announcementOnly': true,
      };

  static ChatConfig fromJson(Map<String, dynamic> json) => ChatConfig(
        allowDownloads: json['allowDownloads'] as bool? ?? true,
        allowForwarding: json['allowForwarding'] as bool? ?? true,
        expiryDurationMs: json['expiryDurationMs'] as int?,
        editWindowMs: json['editWindowMs'] as int?,
        readReceipts: json['readReceipts'] as bool? ?? true,
        typingIndicators: json['typingIndicators'] as bool? ?? true,
        announcementOnly: json['announcementOnly'] as bool? ?? false,
      );

  /// Value equality — so that "has something changed?" can be answered.
  ///
  /// WHY IT WAS MISSING AND WHAT IT COST (30.08.). For direct chats
  /// a configuration change is a PROPOSAL to the other side
  /// (`CleonaService.updateChatConfig`) that appears there as a banner with
  /// "Accept / Reject". The settings dialog called it on
  /// save UNCONDITIONALLY. Without value equality one could not even
  /// check whether something had changed — `!=` would have compared identity
  /// and always delivered `true`.
  ///
  /// Consequence in the field: the Secure/Speed switch lies in the same dialog, but is
  /// a ONE-SIDED, LOCAL choice of the sender (§12) and is not
  /// in this class at all. Whoever flipped it nevertheless sent the other side
  /// a negotiation proposal — the owner repeatedly received
  /// requests for changes he had never made. Each also cost
  /// a full Secure placement (`m x R`, in the field 18
  /// control frames).
  @override
  bool operator ==(Object other) =>
      other is ChatConfig &&
      other.allowDownloads == allowDownloads &&
      other.allowForwarding == allowForwarding &&
      other.expiryDurationMs == expiryDurationMs &&
      other.editWindowMs == editWindowMs &&
      other.readReceipts == readReceipts &&
      other.typingIndicators == typingIndicators &&
      other.announcementOnly == announcementOnly;

  @override
  int get hashCode => Object.hash(allowDownloads, allowForwarding,
      expiryDurationMs, editWindowMs, readReceipts, typingIndicators,
      announcementOnly);
}

/// Conversation state.
class Conversation {
  final String id; // nodeIdHex for DMs, groupIdHex for groups, channelIdHex for channels
  String displayName;

  /// The messages of this conversation — **complete only after `ensureLoaded`**
  /// (S366, stage B).
  ///
  /// At start the service loads only the conversation data and the YOUNGEST
  /// message (for the preview in the list). The history comes from
  /// the store as soon as somebody needs it. The reason was measured: with
  /// the full stock the start cost 3 497 ms at 150 000 messages
  /// and a **1 005 MB** memory peak, and the app does not use
  /// `largeHeap` — at around 50 000 messages the profile no longer loads.
  ///
  /// **Whoever looks in here without `ensureLoaded` possibly sees only
  /// the last message** and takes it for the whole history. Exactly
  /// against that `test/smoke/smoke_lazy_load_deckung.dart` holds.
  final List<UiMessage> messages;

  /// `true` as soon as [messages] carries the complete history.
  /// A freshly created conversation is complete by construction —
  /// it has nothing yet that could be missing.
  bool messagesLoaded = true;

  /// How many messages this conversation has in total — **including the
  /// ones not loaded**.
  ///
  /// Without this field every count would have to load the whole history and
  /// would thereby bring back exactly the memory peak against which stage B
  /// is built. The value comes from the store at start
  /// (`countMessagesOf`) and is updated on every insertion;
  /// `ensureLoaded` sets it to `messages.length` and thereby heals any
  /// deviation.
  int totalMessages = 0;
  int unreadCount;
  DateTime lastActivity;
  String? profilePictureBase64;
  final bool isGroup;
  final bool isChannel;
  ChatConfig config;
  /// Pending config proposal from DM partner (null = no pending proposal).
  ChatConfig? pendingConfigProposal;
  /// Who proposed the pending config (nodeIdHex of proposer).
  String? pendingConfigProposer;
  /// §21.5.4 "In 1:1, the change requires consent": an acceptance from the
  /// partner that does not answer an open proposal of this identity seen on
  /// this device — kept, not applied (at most one per conversation; a newer
  /// one replaces it). It is applied when the identity's own proposal of
  /// exactly these values arrives from another own device (D-72), and
  /// dropped by an own proposal of other values or an own answer
  /// (S407-OFFEN-EINST O-1).
  ChatConfig? parkedConfigAcceptance;
  /// At least one message here carries a deadline of its own
  /// ([UiMessage.expiryMs]). The expiry sweep visits a conversation whose
  /// deadline was switched off later only because of this mark — existing
  /// messages keep theirs (§21.5.3).
  bool expiryPending = false;
  /// Marked as favorite.
  bool isFavorite;
  /// Per-conversation notification toggle (null = use identity default).
  bool? notificationsEnabled;
  /// Per-conversation notification sound (null = use identity default).
  String? notificationSoundName;
  /// §9.4 "Automatic loading": what this chat sets differently from the
  /// device (null = nothing).
  ChatAutoLoad? autoLoad;

  Conversation({
    required this.id,
    required this.displayName,
    List<UiMessage>? messages,
    this.unreadCount = 0,
    DateTime? lastActivity,
    this.profilePictureBase64,
    this.isGroup = false,
    this.isChannel = false,
    ChatConfig? config,
    this.pendingConfigProposal,
    this.pendingConfigProposer,
    this.parkedConfigAcceptance,
    this.isFavorite = false,
    this.notificationsEnabled,
    this.notificationSoundName,
    this.autoLoad,
  })  : messages = messages ?? [],
        lastActivity = lastActivity ?? DateTime.now(),
        config = config ?? ChatConfig();

  Map<String, dynamic> toJson() => {
        'id': id,
        'displayName': displayName,
        'unreadCount': unreadCount,
        'lastActivity': lastActivity.millisecondsSinceEpoch,
        if (isGroup) 'isGroup': true,
        if (isChannel) 'isChannel': true,
        if (profilePictureBase64 != null) 'profilePicture': profilePictureBase64,
        'config': config.toJson(),
        if (pendingConfigProposal != null) 'pendingConfigProposal': pendingConfigProposal!.toJson(),
        if (pendingConfigProposer != null) 'pendingConfigProposer': pendingConfigProposer,
        if (parkedConfigAcceptance != null)
          'parkedConfigAcceptance': parkedConfigAcceptance!.toJson(),
        if (isFavorite) 'isFavorite': true,
        if (notificationsEnabled != null) 'notificationsEnabled': notificationsEnabled,
        if (notificationSoundName != null) 'notificationSoundName': notificationSoundName,
        if (autoLoad != null) 'autoLoad': autoLoad!.toJson(),
        'messages': messages.map((m) => m.toJson()).toList(),
      };

  static Conversation fromJson(Map<String, dynamic> json) {
    final msgs = (json['messages'] as List<dynamic>?)
            ?.map((m) => UiMessage.fromJson(m as Map<String, dynamic>))
            .toList() ??
        [];
    return Conversation(
      id: json['id'] as String? ?? '',
      displayName: json['displayName'] as String? ?? '',
      messages: msgs,
      unreadCount: json['unreadCount'] as int? ?? 0,
      lastActivity: DateTime.fromMillisecondsSinceEpoch(
          json['lastActivity'] as int? ?? 0),
      isGroup: json['isGroup'] as bool? ?? false,
      isChannel: json['isChannel'] as bool? ?? false,
      profilePictureBase64: json['profilePicture'] as String?,
      config: json['config'] != null
          ? ChatConfig.fromJson(json['config'] as Map<String, dynamic>)
          : null,
      pendingConfigProposal: json['pendingConfigProposal'] != null
          ? ChatConfig.fromJson(json['pendingConfigProposal'] as Map<String, dynamic>)
          : null,
      pendingConfigProposer: json['pendingConfigProposer'] as String?,
      parkedConfigAcceptance: json['parkedConfigAcceptance'] != null
          ? ChatConfig.fromJson(
              json['parkedConfigAcceptance'] as Map<String, dynamic>)
          : null,
      isFavorite: json['isFavorite'] as bool? ?? false,
      notificationsEnabled: json['notificationsEnabled'] as bool?,
      notificationSoundName: json['notificationSoundName'] as String?,
      autoLoad: json['autoLoad'] == null
          ? null
          : ChatAutoLoad.fromJson(json['autoLoad'] as Map<String, dynamic>),
    );
  }
}

/// Group member info.
class GroupMemberInfo {
  final String nodeIdHex;

  /// A member's name is a person's display name — not necessarily a
  /// contact's — and is logged (`cleona_service.dart` "Role changed: …").
  /// Registered with [LogRedaction] in constructor and setter, as
  /// [ContactInfo.displayName] (S438; v4_2 §4.5.3).
  String _displayName;
  String get displayName => _displayName;
  set displayName(String v) {
    _displayName = v;
    LogRedaction.registerName(v);
  }

  String role; // "owner", "admin", "member"
  Uint8List? ed25519Pk;
  Uint8List? x25519Pk;
  Uint8List? mlKemPk;

  /// B-3 (v4_2 §16.2.2, D-36): the member's address as the member itself
  /// signed it on joining (mycelium `group_member.dart`), and both
  /// signatures — `null` until the member has joined. Only a CHECKED entry
  /// is kept (`cleona_service_group_pairs.dart`).
  Uint8List? address;
  Uint8List? addressSigEd25519;
  Uint8List? addressSigMlDsa;

  /// Its fixed neighbours as the inviter knew them (neighbour-list codec).
  Uint8List? neighbours;

  /// S407-UMSCHLAG (v4_2 §4.4.3, §1.2 principle 8): the member said in its own
  /// entry that it reads the envelope with the pair tag (`reads_pair_tag`).
  bool readsPairTag;

  /// Whether THIS device took the member's `GROUP_JOIN` and counted it
  /// (§16.2.2). Not stored and not mirrored: it only tells, when the state
  /// of another own device at the SAME epoch lacks the entry, that this
  /// joining is a step the other device has not seen
  /// (`_groupEntriesKeep`).
  bool joinTakenHere = false;

  /// Whether this member carries a checked, self-signed entry.
  bool get hasSignedEntry =>
      address != null && addressSigEd25519 != null && addressSigMlDsa != null;

  GroupMemberInfo({
    required this.nodeIdHex,
    required String displayName,
    this.role = 'member',
    this.ed25519Pk,
    this.x25519Pk,
    this.mlKemPk,
    this.address,
    this.addressSigEd25519,
    this.addressSigMlDsa,
    this.neighbours,
    this.readsPairTag = false,
  }) : _displayName = displayName {
    LogRedaction.registerName(displayName);
  }

  /// [withEntry] `false` leaves out the signed entry (≈ 6.7 KB per member) —
  /// for the state the GUI reads, which never needs it.
  Map<String, dynamic> toJson({bool withEntry = true}) => {
        'nodeIdHex': nodeIdHex,
        'displayName': displayName,
        'role': role,
        if (ed25519Pk != null) 'ed25519Pk': bytesToHex(ed25519Pk!),
        if (x25519Pk != null) 'x25519Pk': bytesToHex(x25519Pk!),
        if (mlKemPk != null) 'mlKemPk': bytesToHex(mlKemPk!),
        if (withEntry && hasSignedEntry) ...{
          'address': bytesToHex(address!),
          'addressSigEd25519': bytesToHex(addressSigEd25519!),
          'addressSigMlDsa': bytesToHex(addressSigMlDsa!),
          if (neighbours != null) 'neighbours': bytesToHex(neighbours!),
          if (readsPairTag) 'readsPairTag': true,
        },
      };

  static GroupMemberInfo fromJson(Map<String, dynamic> json) {
    Uint8List? bytes(String k) =>
        json[k] != null ? hexToBytes(json[k] as String) : null;
    return GroupMemberInfo(
      nodeIdHex: json['nodeIdHex'] as String,
      displayName: json['displayName'] as String? ?? '',
      role: json['role'] as String? ?? 'member',
      ed25519Pk: bytes('ed25519Pk'),
      x25519Pk: bytes('x25519Pk'),
      mlKemPk: bytes('mlKemPk'),
      address: bytes('address'),
      addressSigEd25519: bytes('addressSigEd25519'),
      addressSigMlDsa: bytes('addressSigMlDsa'),
      neighbours: bytes('neighbours'),
      readsPairTag: json['readsPairTag'] == true,
    );
  }
}

/// Group info.
class GroupInfo {
  final String groupIdHex;

  /// The group name is USER CONTENT — on 06.09.2026 it stood in plain text at 20
  /// log sites (`channel_moderation_service.dart`,
  /// `cleona_service_pure.dart:676`, `group_call_manager.dart:165`).
  /// Every set registers it with [LogRedaction]; the replacement
  /// then happens at the sink point in `CLogger`, not at the
  /// log sites. Constructor AND setter, because a field that is registered only in the
  /// constructor would be in plain text again after a rename.
  String _name;
  String get name => _name;
  set name(String v) {
    _name = v;
    LogRedaction.registerName(v, kind: 'group');
  }

  String? description;
  String? pictureBase64;
  final Map<String, GroupMemberInfo> members; // nodeIdHex -> member
  String ownerNodeIdHex;
  DateTime createdAt;
  int membershipEpoch;

  /// §14.7.4: withhold this node's delivery status from the other members'
  /// UI. Purely local and unilateral — never negotiated, never distributed as
  /// configuration; it rides as a bit on each outgoing DELIVERY_RECEIPT.
  /// Default false = disclose.
  bool withholdDeliveryStatus;

  /// B-3 (v4_2 §16.2.2): "Joining is an explicit act of the invitee; only
  /// then are its group pairs formed." `false` from an invitation until the
  /// user joins; the creator is joined.
  bool joined;

  /// Who invited this identity (UserID hex) — the explicit join goes there.
  String? inviterNodeIdHex;

  /// §16.2.2: "When every other member has left or been removed and the own
  /// identity is the only member, the application asks once whether to
  /// delete the group." `null` — nothing to ask; [kGroupAloneDue] — the
  /// question waits for the user; [kGroupAloneAnswered] — asked, kept, never
  /// again. Local to this device (not taken from another own device).
  String? aloneQuestion;

  /// Whether the question of [aloneQuestion] waits for the user.
  bool get aloneQuestionDue => aloneQuestion == kGroupAloneDue;
  /// Read from a profile of 4.2.10 or older: its switch for loading images
  /// was off here. Moved into [Conversation.autoLoad] at start and then
  /// `false` for good.
  bool formerImagesOff;

  /// §16.2.2 (S407 group profile): members a change of name, description or
  /// image made on this device did not reach, because they had not shown
  /// the capability; each is told the whole profile when its capability
  /// notice arrives (`cleona_service_group_profile.dart`).
  final Set<String> profileOwed;

  /// §16.2.2: the epoch that the last change of name, description or image
  /// made or taken on this device named; 0: none yet. A member list of this
  /// epoch or an older one was built before that change and does not undo it
  /// (`_listBringsProfile`, S469 RCA27-1).
  int profileEpoch;

  GroupInfo({
    required this.groupIdHex,
    required String name,
    this.description,
    this.pictureBase64,
    Map<String, GroupMemberInfo>? members,
    required this.ownerNodeIdHex,
    DateTime? createdAt,
    this.membershipEpoch = 0,
    this.withholdDeliveryStatus = false,
    this.joined = true,
    this.inviterNodeIdHex,
    this.aloneQuestion,
    this.formerImagesOff = false,
    Set<String>? profileOwed,
    this.profileEpoch = 0,
  })  : _name = name,
        members = members ?? {},
        profileOwed = profileOwed ?? {},
        createdAt = createdAt ?? DateTime.now() {
    LogRedaction.registerName(name, kind: 'group');
  }

  /// [withEntries] `false`: the member entries without their signed
  /// addresses ([GroupMemberInfo.toJson]) — for the GUI state.
  Map<String, dynamic> toJson({bool withEntries = true}) => {
        'groupIdHex': groupIdHex,
        'name': name,
        'description': description,
        'pictureBase64': pictureBase64,
        'ownerNodeIdHex': ownerNodeIdHex,
        'createdAt': createdAt.millisecondsSinceEpoch,
        'members': members.map(
            (k, v) => MapEntry(k, v.toJson(withEntry: withEntries))),
        'membershipEpoch': membershipEpoch,
        'withholdDeliveryStatus': withholdDeliveryStatus,
        'joined': joined,
        if (inviterNodeIdHex != null) 'inviterNodeIdHex': inviterNodeIdHex,
        if (aloneQuestion != null) 'aloneQuestion': aloneQuestion,
        if (formerImagesOff) 'alwaysLoadImages': false,
        if (profileOwed.isNotEmpty) 'profileOwed': profileOwed.toList(),
        if (profileEpoch > 0) 'profileEpoch': profileEpoch,
      };

  static GroupInfo fromJson(Map<String, dynamic> json) {
    final membersMap = <String, GroupMemberInfo>{};
    final m = json['members'] as Map<String, dynamic>?;
    if (m != null) {
      for (final e in m.entries) {
        membersMap[e.key] = GroupMemberInfo.fromJson(e.value as Map<String, dynamic>);
      }
    }
    return GroupInfo(
      groupIdHex: json['groupIdHex'] as String,
      name: json['name'] as String? ?? '',
      description: json['description'] as String?,
      pictureBase64: json['pictureBase64'] as String?,
      ownerNodeIdHex: json['ownerNodeIdHex'] as String? ?? '',
      createdAt: DateTime.fromMillisecondsSinceEpoch(json['createdAt'] as int? ?? 0),
      members: membersMap,
      membershipEpoch: json['membershipEpoch'] as int? ?? 0,
      withholdDeliveryStatus: json['withholdDeliveryStatus'] as bool? ?? false,
      joined: json['joined'] as bool? ?? true,
      inviterNodeIdHex: json['inviterNodeIdHex'] as String?,
      aloneQuestion: switch (json['aloneQuestion']) {
        kGroupAloneDue => kGroupAloneDue,
        kGroupAloneAnswered => kGroupAloneAnswered,
        _ => null,
      },
      formerImagesOff: json['alwaysLoadImages'] == false,
      profileOwed: {
        for (final h in json['profileOwed'] as List? ?? const []) h as String
      },
      profileEpoch: json['profileEpoch'] as int? ?? 0,
    );
  }
}

/// Channel member info.
class ChannelMemberInfo {
  final String nodeIdHex;

  /// A subscriber's display name; logged ("Role changed: …",
  /// "CHANNEL_UPDATE broadcast: …"). Registered as [GroupMemberInfo.displayName].
  String _displayName;
  String get displayName => _displayName;
  set displayName(String v) {
    _displayName = v;
    LogRedaction.registerName(v);
  }

  String role; // "owner", "admin", "subscriber"
  Uint8List? ed25519Pk;
  Uint8List? x25519Pk;
  Uint8List? mlKemPk;

  /// §16.2.2, §4.3 (as [GroupMemberInfo]): the subscriber's address as it
  /// signed it itself for this channel, both signatures, and its fixed
  /// neighbours as the inviter knew them — the base of a group pair with a
  /// co-subscriber who is not a contact. `null` until it signed.
  Uint8List? address;
  Uint8List? addressSigEd25519;
  Uint8List? addressSigMlDsa;
  Uint8List? neighbours;

  /// As [GroupMemberInfo.joinTakenHere] (`_channelEntriesKeep`).
  bool joinTakenHere = false;

  /// Whether this member carries a checked, self-signed entry.
  bool get hasSignedEntry =>
      address != null && addressSigEd25519 != null && addressSigMlDsa != null;

  /// §16.2.2, D-21 (S407 channel step 1): what the member showed in its
  /// acceptance (`GroupJoin.capabilities`); 0 for a device of an older 4.2
  /// version or before its acceptance arrived. Kept by owner and admins.
  int capabilities;

  /// §16.2.2 (S407 channel step 1): for a subscriber, the epoch of the
  /// short list (owner, admins and itself) it was last given; 0 while it
  /// holds the complete list. Kept by owner and admins.
  int viewEpoch;

  ChannelMemberInfo({
    required this.nodeIdHex,
    required String displayName,
    this.role = 'subscriber',
    this.ed25519Pk,
    this.x25519Pk,
    this.mlKemPk,
    this.address,
    this.addressSigEd25519,
    this.addressSigMlDsa,
    this.neighbours,
    this.capabilities = 0,
    this.viewEpoch = 0,
  }) : _displayName = displayName {
    LogRedaction.registerName(displayName);
  }

  /// [withEntry] `false` leaves out the signed entry — for the GUI.
  Map<String, dynamic> toJson({bool withEntry = true}) => {
        'nodeIdHex': nodeIdHex,
        'displayName': displayName,
        'role': role,
        if (ed25519Pk != null) 'ed25519Pk': bytesToHex(ed25519Pk!),
        if (x25519Pk != null) 'x25519Pk': bytesToHex(x25519Pk!),
        if (mlKemPk != null) 'mlKemPk': bytesToHex(mlKemPk!),
        if (withEntry && hasSignedEntry) ...{
          'address': bytesToHex(address!),
          'addressSigEd25519': bytesToHex(addressSigEd25519!),
          'addressSigMlDsa': bytesToHex(addressSigMlDsa!),
          if (neighbours != null) 'neighbours': bytesToHex(neighbours!),
        },
        if (capabilities != 0) 'capabilities': capabilities,
        if (viewEpoch != 0) 'viewEpoch': viewEpoch,
      };

  static ChannelMemberInfo fromJson(Map<String, dynamic> json) {
    Uint8List? bytes(String k) =>
        json[k] != null ? hexToBytes(json[k] as String) : null;
    return ChannelMemberInfo(
      nodeIdHex: json['nodeIdHex'] as String,
      displayName: json['displayName'] as String? ?? '',
      role: json['role'] as String? ?? 'subscriber',
      ed25519Pk: bytes('ed25519Pk'),
      x25519Pk: bytes('x25519Pk'),
      mlKemPk: bytes('mlKemPk'),
      address: bytes('address'),
      addressSigEd25519: bytes('addressSigEd25519'),
      addressSigMlDsa: bytes('addressSigMlDsa'),
      neighbours: bytes('neighbours'),
      capabilities: json['capabilities'] as int? ?? 0,
      viewEpoch: json['viewEpoch'] as int? ?? 0,
    );
  }
}

/// Channel info.
class ChannelInfo {
  final String channelIdHex;

  /// Like [GroupInfo.name]. A PUBLIC channel carries its name
  /// in the DHT index anyway — but `isPublic` is switchable, and a
  /// private channel name is user content like any other. An exception
  /// "only if public" would thus have queried a state that
  /// changes, and diagnosis loses nothing: the log lines that
  /// carry the name almost all additionally carry `channelIdHex`.
  String _name;
  String get name => _name;
  set name(String v) {
    _name = v;
    LogRedaction.registerName(v, kind: 'channel');
  }

  String? description;
  String? pictureBase64;
  final Map<String, ChannelMemberInfo> members; // nodeIdHex -> member
  String ownerNodeIdHex;
  DateTime createdAt;
  /// Public channel (discoverable via DHT search) vs private (invite-only).
  bool isPublic;
  /// Content-Rating: true = NSFW (requires isAdult to view).
  bool isAdult;
  /// Primary language (de/en/es/hu/sv/multi).
  String language;
  /// Channel category (e.g. 'general', 'tech', 'news', 'music', 'gaming').
  String category;
  /// Bad Badge level (0=none, 1=questionable, 2=repeatedlyMisleading, 3=permanent).
  int badBadgeLevel;
  /// Timestamp when bad badge was assigned (for probation tracking).
  DateTime? badBadgeSince;
  /// Whether admin submitted a correction after bad badge.
  bool correctionSubmitted;
  /// Temporarily hidden due to CSAM reports (Stage 2).
  bool isCsamHidden;
  /// When CSAM hiding started.
  DateTime? csamHiddenSince;
  /// CSAM Stage 3: extended-hidden, objection window active.
  bool csamStage3Active;
  /// CSAM Stage 3: when the objection window ends (14d after threshold).
  DateTime? csamObjectionWindowEnd;
  /// CSAM Stage 3: jury ID of the plausibility jury (if active).
  String? csamObjectionJuryId;
  /// Permanently tombstoned (jury verdict: deleteChannel).
  bool tombstoned;

  /// GM-4 (§9.1.4): monotonic membership epoch for consistency detection.
  /// At a subscriber holding the short list ([roleView]) only a number —
  /// the membership epoch owner and admins keep (§16.2.2).
  int membershipEpoch;

  /// §16.2.2 (S407 channel step 1): the epoch of the role state — owner and
  /// admins with their roles —, which every member holds; the membership
  /// epoch of the last change of that state. 0: not known yet.
  int roleEpoch;

  /// §16.2.2: this device is a subscriber and holds the short list — the
  /// owner, the admins and itself; [viewEpoch] is the epoch that list came
  /// with.
  bool roleView;
  int viewEpoch;

  /// Read from a profile of 4.2.10 or older: its switch for loading images
  /// was off here. Moved into [Conversation.autoLoad] at start and then
  /// `false` for good.
  bool formerImagesOff;

  /// §16.2.2 (S407 group profile): as [GroupInfo.profileOwed].
  final Set<String> profileOwed;

  /// §16.2.2: as [GroupInfo.profileEpoch], in the epoch this device orders
  /// the lists of the channel by (`_roleHeldEpoch`).
  int profileEpoch;

  ChannelInfo({
    required this.channelIdHex,
    required String name,
    this.description,
    this.pictureBase64,
    Map<String, ChannelMemberInfo>? members,
    required this.ownerNodeIdHex,
    DateTime? createdAt,
    this.isPublic = false,
    // false, matching fromJson and the compact wire format: toJson writes
    // 'isAdult' ONLY when true, so absence means "not adult" by definition.
    // The default of true was not merely a trap — it fired (verified
    // 2026-07-28): a constructor call that omitted the argument flagged the
    // channel 18+, persisted it that way, showed the red badge and filtered
    // it out of every default channel search. That call was the channel
    // restore of the V3 restore path, removed in S398 (finding R-1).
    this.isAdult = false,
    this.language = 'de',
    this.category = 'general',
    this.badBadgeLevel = 0,
    this.badBadgeSince,
    this.correctionSubmitted = false,
    this.isCsamHidden = false,
    this.csamHiddenSince,
    this.csamStage3Active = false,
    this.csamObjectionWindowEnd,
    this.csamObjectionJuryId,
    this.tombstoned = false,
    this.membershipEpoch = 0,
    this.roleEpoch = 0,
    this.roleView = false,
    this.viewEpoch = 0,
    this.formerImagesOff = false,
    Set<String>? profileOwed,
    this.profileEpoch = 0,
  })  : _name = name,
        members = members ?? {},
        profileOwed = profileOwed ?? {},
        createdAt = createdAt ?? DateTime.now() {
    LogRedaction.registerName(name, kind: 'channel');
  }

  /// [withEntries] `false`: the member entries without their signed
  /// address — for the state the GUI reads.
  Map<String, dynamic> toJson({bool withEntries = true}) => {
        'channelIdHex': channelIdHex,
        'name': name,
        'description': description,
        'pictureBase64': pictureBase64,
        'ownerNodeIdHex': ownerNodeIdHex,
        'createdAt': createdAt.millisecondsSinceEpoch,
        'members': members
            .map((k, v) => MapEntry(k, v.toJson(withEntry: withEntries))),
        if (isPublic) 'isPublic': true,
        if (isAdult) 'isAdult': true,
        'language': language,
        if (category != 'general') 'category': category,
        if (badBadgeLevel > 0) 'badBadgeLevel': badBadgeLevel,
        if (badBadgeSince != null) 'badBadgeSince': badBadgeSince!.millisecondsSinceEpoch,
        if (correctionSubmitted) 'correctionSubmitted': true,
        if (isCsamHidden) 'isCsamHidden': true,
        if (csamHiddenSince != null) 'csamHiddenSince': csamHiddenSince!.millisecondsSinceEpoch,
        if (csamStage3Active) 'csamStage3Active': true,
        if (csamObjectionWindowEnd != null) 'csamObjectionWindowEnd': csamObjectionWindowEnd!.millisecondsSinceEpoch,
        if (csamObjectionJuryId != null) 'csamObjectionJuryId': csamObjectionJuryId,
        if (tombstoned) 'tombstoned': true,
        if (membershipEpoch > 0) 'membershipEpoch': membershipEpoch,
        if (roleEpoch > 0) 'roleEpoch': roleEpoch,
        if (roleView) 'roleView': true,
        if (viewEpoch > 0) 'viewEpoch': viewEpoch,
        if (formerImagesOff) 'alwaysLoadImages': false,
        if (profileOwed.isNotEmpty) 'profileOwed': profileOwed.toList(),
        if (profileEpoch > 0) 'profileEpoch': profileEpoch,
      };

  static ChannelInfo fromJson(Map<String, dynamic> json) {
    final membersMap = <String, ChannelMemberInfo>{};
    final m = json['members'] as Map<String, dynamic>?;
    if (m != null) {
      for (final e in m.entries) {
        membersMap[e.key] = ChannelMemberInfo.fromJson(e.value as Map<String, dynamic>);
      }
    }
    return ChannelInfo(
      channelIdHex: json['channelIdHex'] as String,
      name: json['name'] as String? ?? '',
      description: json['description'] as String?,
      pictureBase64: json['pictureBase64'] as String?,
      ownerNodeIdHex: json['ownerNodeIdHex'] as String? ?? '',
      createdAt: DateTime.fromMillisecondsSinceEpoch(json['createdAt'] as int? ?? 0),
      members: membersMap,
      isPublic: json['isPublic'] as bool? ?? false,
      isAdult: json['isAdult'] as bool? ?? false,
      language: json['language'] as String? ?? 'de',
      category: json['category'] as String? ?? 'general',
      badBadgeLevel: json['badBadgeLevel'] as int? ?? 0,
      badBadgeSince: json['badBadgeSince'] != null
          ? DateTime.fromMillisecondsSinceEpoch(json['badBadgeSince'] as int)
          : null,
      correctionSubmitted: json['correctionSubmitted'] as bool? ?? false,
      isCsamHidden: json['isCsamHidden'] as bool? ?? false,
      csamHiddenSince: json['csamHiddenSince'] != null
          ? DateTime.fromMillisecondsSinceEpoch(json['csamHiddenSince'] as int)
          : null,
      csamStage3Active: json['csamStage3Active'] as bool? ?? false,
      csamObjectionWindowEnd: json['csamObjectionWindowEnd'] != null
          ? DateTime.fromMillisecondsSinceEpoch(json['csamObjectionWindowEnd'] as int)
          : null,
      csamObjectionJuryId: json['csamObjectionJuryId'] as String?,
      tombstoned: json['tombstoned'] as bool? ?? false,
      membershipEpoch: json['membershipEpoch'] as int? ?? 0,
      roleEpoch: json['roleEpoch'] as int? ?? 0,
      roleView: json['roleView'] as bool? ?? false,
      viewEpoch: json['viewEpoch'] as int? ?? 0,
      formerImagesOff: json['alwaysLoadImages'] == false,
      profileOwed: {
        for (final h in json['profileOwed'] as List? ?? const []) h as String
      },
      profileEpoch: json['profileEpoch'] as int? ?? 0,
    );
  }
}

/// DHT Channel Index entry — compact public metadata for search/discovery.
class ChannelIndexEntry {
  final String channelIdHex;
  final String name;
  final String language;
  final String category;
  final bool isAdult;
  final String? description;
  final int subscriberCount;
  final int badBadgeLevel;
  final DateTime? badBadgeSince;
  final bool correctionSubmitted;
  final String ownerNodeIdHex;
  final DateTime createdAt;

  /// §16.3 "Sort signal of the search": the day of the channel's latest
  /// directory renewal — the moment the age of its newest entry counts from
  /// — shown as "last updated"; `null` when no entry of the channel has an
  /// age yet or the entry does not come from the directory (S444 K7, P41-4).
  final DateTime? lastUpdated;

  ChannelIndexEntry({
    required this.channelIdHex,
    required this.name,
    required this.language,
    this.category = 'general',
    // false, matching fromJson and the compact wire format: toJson writes 'a'
    // ONLY when isAdult is true, so absence means "not adult" by definition.
    // A constructor default of true contradicted that contract — the same
    // logical entry was classified differently depending on whether it was
    // built in code or read from JSON, and a code-built entry silently
    // disappeared from search(), which filters !isAdult unless includeAdult is
    // set (channel_index.dart:119-121). Verified 2026-07-28: all four
    // production call sites pass the flag explicitly, so this is a no-op for
    // them and closes the trap for the next one.
    this.isAdult = false,
    this.description,
    this.subscriberCount = 0,
    this.badBadgeLevel = 0,
    this.badBadgeSince,
    this.correctionSubmitted = false,
    required this.ownerNodeIdHex,
    required this.createdAt,
    this.lastUpdated,
  });

  Map<String, dynamic> toJson() => {
        'id': channelIdHex,
        'n': name,
        'l': language,
        if (category != 'general') 'cat': category,
        if (isAdult) 'a': true,
        if (description != null && description!.isNotEmpty) 'd': description,
        's': subscriberCount,
        if (badBadgeLevel > 0) 'b': badBadgeLevel,
        if (badBadgeSince != null) 'bs': badBadgeSince!.millisecondsSinceEpoch,
        if (correctionSubmitted) 'cs': true,
        'o': ownerNodeIdHex,
        'c': createdAt.millisecondsSinceEpoch,
        if (lastUpdated != null) 'lu': lastUpdated!.millisecondsSinceEpoch,
      };

  static ChannelIndexEntry fromJson(Map<String, dynamic> json) => ChannelIndexEntry(
        channelIdHex: json['id'] as String? ?? '',
        name: json['n'] as String? ?? '',
        language: json['l'] as String? ?? 'de',
        category: json['cat'] as String? ?? 'general',
        isAdult: json['a'] as bool? ?? false,
        description: json['d'] as String?,
        subscriberCount: json['s'] as int? ?? 0,
        badBadgeLevel: json['b'] as int? ?? 0,
        badBadgeSince: json['bs'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['bs'] as int)
            : null,
        correctionSubmitted: json['cs'] as bool? ?? false,
        ownerNodeIdHex: json['o'] as String? ?? '',
        createdAt: DateTime.fromMillisecondsSinceEpoch(json['c'] as int? ?? 0),
        lastUpdated: json['lu'] is int
            ? DateTime.fromMillisecondsSinceEpoch(json['lu'] as int, isUtc: true)
            : null,
      );
}

// S444 K5: the 3.x report records `ChannelReport` / `PostReport` (with
// `ReportState` / `PostReportState`) stood here — JSON rows of a report kept
// on the device. A report is now an object of the moderation channel
// (§16.4 "Reports", `lib/core/moderation/channel_report.dart`), signed by
// the registered role pseudonym and fed into the cover stream; the service
// follows its own reports there (`ChannelModerationService`).

/// Jury request sent to a juror.
class JuryRequest {
  final String juryId;
  final String channelIdHex;
  final String reportId;
  final ReportCategory category;
  final List<String> evidencePostIds;
  final String? reportDescription;
  final String? channelName;
  final String? channelLanguage;

  /// §16.4 "The jury sees exactly: channel name, description, language,
  /// Content-Rating, …" — from the directory entry the case carries
  /// (moderation block B6, `juror_pull.dart`).
  final String? channelDescription;

  /// `DirectoryRating.name` (`general` / `nsfw`), same source.
  final String? contentRating;
  final String? requesterNodeIdHex;
  final DateTime sentAt;
  final int epochDay;
  final int juryRound;

  /// A request of the content-blind plausibility jury of the CSAM special
  /// procedure (§16.6 "Admin appeal and content-blind plausibility jury";
  /// S446 P1): [evidencePostIds] is empty and [contentRating] `null`; the
  /// jury "sees exclusively: channel name, description, posting frequency,
  /// and the reporters' text descriptions". [juryId] is the round-0 hash of
  /// the plausibility case, [reportId] the appeal's SHA-256. "Approve" is
  /// the measure of the appeal proceeding, the verdict "fabricated".
  final bool plausibility;

  /// Of a plausibility request: the reporters' text descriptions the case
  /// carries ("of what they claim to have seen"); empty otherwise.
  final List<String> reporterDescriptions;
  JuryVoteResult? vote;
  DateTime? votedAt;

  JuryRequest({
    required this.juryId,
    required this.channelIdHex,
    required this.reportId,
    required this.category,
    this.evidencePostIds = const [],
    this.reportDescription,
    this.channelName,
    this.channelLanguage,
    this.channelDescription,
    this.contentRating,
    this.requesterNodeIdHex,
    DateTime? sentAt,
    this.epochDay = 0,
    this.juryRound = 0,
    this.plausibility = false,
    this.reporterDescriptions = const [],
    this.vote,
    this.votedAt,
  }) : sentAt = sentAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {
        'juryId': juryId,
        'channelIdHex': channelIdHex,
        'reportId': reportId,
        'category': category.index,
        'evidencePostIds': evidencePostIds,
        if (reportDescription != null) 'reportDescription': reportDescription,
        if (channelName != null) 'channelName': channelName,
        if (channelLanguage != null) 'channelLanguage': channelLanguage,
        if (channelDescription != null) 'channelDescription': channelDescription,
        if (contentRating != null) 'contentRating': contentRating,
        if (requesterNodeIdHex != null) 'requesterNodeIdHex': requesterNodeIdHex,
        'sentAt': sentAt.millisecondsSinceEpoch,
        'epochDay': epochDay,
        'juryRound': juryRound,
        if (plausibility) 'plausibility': true,
        if (reporterDescriptions.isNotEmpty)
          'reporterDescriptions': reporterDescriptions,
        // Wire field consumed by `JuryRequest.hasVoted` in
        // test/e2e/lib/ipc-client.ts (moderation.spec.ts,
        // moderation-lab.ts) — derived, not stored separately, so it can
        // never drift from `vote`. Always present (not `if`-guarded like
        // `vote`/`votedAt` above) because readers filter on the boolean
        // itself, not on its absence.
        'hasVoted': vote != null,
        if (vote != null) 'vote': vote!.index,
        if (votedAt != null) 'votedAt': votedAt!.millisecondsSinceEpoch,
      };

  static JuryRequest fromJson(Map<String, dynamic> json) => JuryRequest(
        juryId: json['juryId'] as String,
        channelIdHex: json['channelIdHex'] as String,
        reportId: json['reportId'] as String,
        category: ReportCategory.values[json['category'] as int? ?? 0],
        evidencePostIds: (json['evidencePostIds'] as List<dynamic>?)
                ?.cast<String>() ??
            [],
        reportDescription: json['reportDescription'] as String?,
        channelName: json['channelName'] as String?,
        channelLanguage: json['channelLanguage'] as String?,
        channelDescription: json['channelDescription'] as String?,
        contentRating: json['contentRating'] as String?,
        requesterNodeIdHex: json['requesterNodeIdHex'] as String?,
        sentAt: DateTime.fromMillisecondsSinceEpoch(json['sentAt'] as int? ?? 0),
        epochDay: json['epochDay'] as int? ?? 0,
        juryRound: json['juryRound'] as int? ?? 0,
        plausibility: json['plausibility'] == true,
        reporterDescriptions: (json['reporterDescriptions'] as List<dynamic>?)
                ?.cast<String>() ??
            const [],
        vote: json['vote'] != null ? JuryVoteResult.values[json['vote'] as int] : null,
        votedAt: json['votedAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['votedAt'] as int)
            : null,
      );
}

/// One evidence post of a jury request as the juror's device collected it
/// (§16.4 "The jury sees exactly: … the evidence posts of the case"; S446
/// K8c). [reference] is the evidence-post reference the case names (hex);
/// [available] is `false` when no keeper hands the post out any more (it
/// keeps 7 days) or the post handed out did not pass the check — the
/// reference stays. Held in memory only, never stored as a message.
class JuryEvidencePost {
  final String reference;
  final bool available;
  final String? text;
  final String? filename;
  final String? mimeType;

  /// The image of the post as posted (§16.4, D-151 (4)): the inline object
  /// it names, loaded when the request opens — in memory only, never
  /// written to a file, the media store or a disk cache, and not kept by
  /// the service after it handed it out. `null` for a post without an
  /// image or when no keeper handed the image out.
  final Uint8List? image;

  const JuryEvidencePost({
    required this.reference,
    required this.available,
    this.text,
    this.filename,
    this.mimeType,
    this.image,
  });

  /// This post with [bytes] as its image.
  JuryEvidencePost withImage(Uint8List bytes) => JuryEvidencePost(
        reference: reference,
        available: available,
        text: text,
        filename: filename,
        mimeType: mimeType,
        image: bytes,
      );

  Map<String, dynamic> toJson() => {
        'reference': reference,
        'available': available,
        if (text != null) 'text': text,
        if (filename != null) 'filename': filename,
        if (mimeType != null) 'mimeType': mimeType,
        if (image != null) 'image': base64Encode(image!),
      };

  static JuryEvidencePost fromJson(Map<String, dynamic> json) {
    final image = json['image'];
    Uint8List? bytes;
    if (image is String) {
      try {
        bytes = base64Decode(image);
      } on FormatException {
        bytes = null;
      }
    }
    return JuryEvidencePost(
      reference: json['reference'] as String? ?? '',
      available: json['available'] == true,
      text: json['text'] as String?,
      filename: json['filename'] as String?,
      mimeType: json['mimeType'] as String?,
      image: bytes,
    );
  }
}

/// Jury vote result (matches JuryVote in moderation_config and the wire
/// byte of `VoteChoice` in `jury_vote.dart`: the same three, same order).
enum JuryVoteResult { approve, reject, abstain }

/// What became of a vote (`cast_jury_vote`; §16.4 "Vote via Linkable Ring
/// Signature"; S444 K5). Stable names over IPC — never the index.
enum JuryVoteOutcome {
  /// Signed and handed to the cover stream, unbundled (§16.5 (3)).
  cast('cast'),

  /// No such request on this device, or its round is not this pseudonym's.
  unknownRequest('unknown_request'),

  /// This request was voted on already (the key image counts once,
  /// §16.4 "Double vote").
  alreadyVoted('already_voted'),

  /// The case or one of its ages is not held here yet (no ring to sign in).
  caseNotHeld('case_not_held'),

  /// No role pseudonym, or the cover stream is not attached.
  unavailable('unavailable');

  const JuryVoteOutcome(this.wireName);
  final String wireName;

  static JuryVoteOutcome fromWire(Object? v) {
    for (final o in values) {
      if (o.wireName == v) return o;
    }
    return unavailable;
  }
}

/// What became of an objection (`file_objection`; §16.4 "The objection";
/// S444 K5). Stable names over IPC.
enum ObjectionOutcome {
  /// Signed and deposited (§16.4 "The objection", §16.5 "Feed-in").
  filed('filed'),

  /// An own objection against this verdict is held already.
  alreadyFiled('already_filed'),

  /// No first tombstone verdict of the channel is held, or its objection
  /// period is over.
  nothingToObject('nothing_to_object'),

  /// This identity's pseudonym is neither owner nor admin of the channel's
  /// directory entry.
  notOperator('not_operator'),

  /// No role pseudonym, or the moderation channel is not attached.
  unavailable('unavailable');

  const ObjectionOutcome(this.wireName);
  final String wireName;

  static ObjectionOutcome fromWire(Object? v) {
    for (final o in values) {
      if (o.wireName == v) return o;
    }
    return unavailable;
  }
}

/// Contact information (public, used across IPC boundary).
/// One authorized device of a CONTACT, as carried by the §14.5 path-2
/// device-set announcement.
///
/// Deliberately a plain storage record rather than
/// `DeviceSigInfo` (`lib/core/identity/rotation_co_auth.dart`): that type is
/// the crypto layer's view and lives on `Uint8List`, while everything in
/// this file round-trips through hex JSON. `toSigInfo()` bridges the two at
/// the one place the quorum check needs it, so neither layer has to know the
/// other's encoding.
class ContactDeviceSigKey {
  final String deviceNodeIdHex;
  final String ed25519PkHex;
  final String mlDsaPkHex;
  final bool isPrimary;

  const ContactDeviceSigKey({
    required this.deviceNodeIdHex,
    required this.ed25519PkHex,
    required this.mlDsaPkHex,
    this.isPrimary = false,
  });

  Map<String, dynamic> toJson() => {
        'deviceNodeId': deviceNodeIdHex,
        'ed25519Pk': ed25519PkHex,
        'mlDsaPk': mlDsaPkHex,
        if (isPrimary) 'isPrimary': true,
      };

  static ContactDeviceSigKey fromJson(Map<String, dynamic> json) =>
      ContactDeviceSigKey(
        deviceNodeIdHex: json['deviceNodeId'] as String? ?? '',
        ed25519PkHex: json['ed25519Pk'] as String? ?? '',
        mlDsaPkHex: json['mlDsaPk'] as String? ?? '',
        isPrimary: json['isPrimary'] as bool? ?? false,
      );
}

/// The name a contact carries until its own introduction arrives (S394-11).
///
/// A MARK in the data, not a text for the screen: the data model knows no
/// language. The surface translates it (`contact_name_pending`) through
/// `shownContactName` in `lib/ui/components/contact_name.dart` (S395).
const String kPendingContactName = 'Pending...';

class ContactInfo {
  Uint8List nodeId;

  /// The contact's names are USER CONTENT (v4_2 §4.5.3: the logger redacts
  /// display names of contacts). Until S438 this was a plain field, and the
  /// handy log of 22.11.2026 carried `Key rotation received from <name>` in
  /// plain text, while the guard `check_log_redaction_models.dart` measured
  /// the unused 3.x `Contact` model. Constructor AND setter register, like
  /// [GroupInfo.name]; the placeholder [kPendingContactName] is a data mark,
  /// not a name, and is left alone.
  String _displayName;
  String get displayName => _displayName;
  set displayName(String v) {
    _displayName = v;
    _registerContactName(v);
  }

  /// Local override for the display name — a name the user chose.
  String? _localAlias;
  String? get localAlias => _localAlias;
  set localAlias(String? v) {
    _localAlias = v;
    _registerContactName(v);
  }

  static void _registerContactName(String? v) {
    if (v == null || v == kPendingContactName) return;
    LogRedaction.registerName(v);
  }
  Uint8List? ed25519Pk;
  Uint8List? mlDsaPk;
  Uint8List? x25519Pk;
  Uint8List? mlKemPk;
  String status; // pending, accepted, rejected, pending_outgoing, storedForDelivery
  String? message;
  String? profilePictureBase64;
  String? pendingNameChange; // Remote name change waiting for user decision
  /// When this contact was accepted (for long-term contact checks).
  DateTime? acceptedAt;
  /// When the own request to this contact went out (`pending_outgoing`):
  /// after 7 days without an answer the invitation's post box no longer
  /// holds it, and the user sends anew if he still wants to (S405 F-1,
  /// owner decision 06.10.2026).
  DateTime? requestedAt;
  /// Verification level (Architecture Section 5.5): unverified, seen, verified, trusted.
  String verificationLevel;
  /// §26 Multi-Device: known device-node-IDs for this contact (learned from senderDeviceNodeId).
  Set<String> deviceNodeIds;

  /// §14.5 path 2 — the contact's DEVICE SET as last announced pairwise.
  ///
  /// This is the store §7.5 always needed and never had. Until S360 the
  /// receiver fed `verifyRotationCoAuth` a compile-time
  /// `const cachedDeviceSigKeys = <DeviceSigInfo>[]`, so every incoming
  /// emergency rotation came out as `RotationCoAuthResult.legacy` and was
  /// applied unchecked. §14.5 does prescribe that branch — but as the
  /// exception for a brand-new or long-absent contact ("A brand-new contact
  /// does not know `N`, a long-absent one has a stale state"), not as the
  /// rule for everyone forever.
  ///
  /// Held per contact and NEVER derivable from anything public: §14.5
  /// rejected the public durable object because it "would make the device
  /// set of every identity enumerable network-wide".
  ///
  /// Serialised as hex triples so the record survives a restart — a device
  /// set that lived only in RAM would be empty again after every daemon
  /// start, i.e. the same universal `legacy` as before, just later.
  List<ContactDeviceSigKey> deviceSigKeys;

  /// Highest `seq` accepted from this contact's device-set announcements.
  ///
  /// Replay defence, and it is load-bearing rather than hygiene: a captured
  /// OLDER announcement carries a LARGER device set, and replaying it would
  /// reinstate a locked-out device as a valid countersigner — which is
  /// exactly the quorum §14.4 is meant to protect. `-1` = never received
  /// one (distinct from seq 0, which is a real first announcement).
  int deviceSetSeq;
  /// Birthday month (1-12), day (1-31), optional year. Feeds the calendar
  /// birthday auto-sync (§23.4). Purely local — never broadcast to other contacts.
  int? birthdayMonth;
  int? birthdayDay;
  int? birthdayYear;

  /// §4.5.4 — when the KEM copy stored here DEMONSTRABLY applied.
  ///
  /// ── WHY THE FIELD WAS MISSING AND WHAT IT COST (S363) ──────────────
  ///
  /// [x25519Pk] and [mlKemPk] had no age. The sealing
  /// (`CleonaService.sendToUser`, step 2) therefore only checks them for
  /// `null` — a sender seals against a generation of which it does
  /// not know whether the other side still holds it at all. §4.5.4
  /// keeps EXACTLY ONE previous generation ("Exactly **one** previous
  /// generation is retained"); two rotation steps old is provably
  /// too old, and the failure is silent on both sides.
  ///
  /// It is filled from the `rotationTimestamp` of the ANNOUNCEMENT
  /// (`proto.KeyRotation.rotationTimestamp`) — i.e. from the time of the
  /// other side, not from the own one. Until S363 this value only went
  /// into the signature buffer and was discarded afterwards.
  ///
  /// ── AND IT IS AT THE SAME TIME THE ORDER ───────────────────────────
  ///
  /// Since S361 this node harvests up to 30 epochs back
  /// (`harvestEpochsPlan`, `depth = kManagementKeepEpochs`). Thus
  /// an OLD announcement can arrive after a newer one. Without a
  /// comparison it would overwrite the fresher keys — a
  /// reset to a generation that the other side no longer
  /// keeps, and at the same time a replay path. `_handleKeyRotation`
  /// therefore compares against this field and discards what is not newer.
  ///
  /// `null` = never applied an announcement. Then [acceptedAt] counts as the
  /// lower bound — the keys were at least that fresh when the contact
  /// was accepted.
  DateTime? kemRotationAt;

  /// The point in time against which the freshness of the KEM copy is measured.
  ///
  /// [kemRotationAt], else [acceptedAt], else `null` (= no measurement
  /// possible, `KemCopyFreshness.unknown`).
  DateTime? get kemSeenAt => kemRotationAt ?? acceptedAt;

  /// A5/A6: Last verified liveness proof from this contact (DELIVERY_RECEIPT
  /// or ApplicationFrame). Device-local — excluded from twin-sync.
  DateTime? lastAckedAt;
  /// A6: Guard for AUTO-REPAIR — only cleared by liveness proof
  /// (DELIVERY_RECEIPT / ApplicationFrame), never by acceptContactRequest.
  /// Device-local — excluded from twin-sync.
  bool autoRepairAttempted;

  /// First-CR-Bootstrap seed (§8.1.1, persisted from QR/NFC scan).
  /// Required for retrying a `pending_outgoing` first-contact CR — the
  /// recipient's User-KEM-PK is unknown until CR-Response arrives, so the
  /// retry must re-encap under the recipient's Device-KEM-PK from the seed.
  /// Cleared once the contact transitions to `accepted` is unnecessary —
  /// these are tiny static fields and survive across re-installs.
  String? seedDeviceIdHex;
  String? seedDxkB64;
  String? seedDmkB64;
  /// rev3: userEd25519Pk trust-anchor from v2 ContactSeed (base64url, no padding).
  String? seedEpB64;

  /// §15.2 — the FOUNDING pubkey of the OTHER SIDE. Set ONCE, NEVER
  /// changed again.
  ///
  /// ── WHY THIS FIELD IS NEEDED ALTHOUGH [ed25519Pk] IS THERE ──────────
  ///
  /// [ed25519Pk] carries the CURRENT signing key of the
  /// other side at any time: every accepted `KEY_ROTATION_BROADCAST` overwrites
  /// it (`CleonaService._setContactTrustAnchor`). For a contact that
  /// has rotated once, the value there is therefore NO LONGER the
  /// founding key — it is the latest one. Whoever forms `K_AB` or the
  /// outbound direction from it computes, after the other side's rotation,
  /// under a different tag than the other side, and the delivery
  /// fails silently (§15.2: "K_AB has exactly one source: the founding
  /// keys of both sides").
  ///
  /// The founding value itself is lost without replacement — there is
  /// no second source from which it could be retrieved. Therefore
  /// it is recorded here BEFORE the first overwriter runs.
  ///
  /// ── ONCE, AND THAT IS ENFORCED HERE, NOT AT THE CALLER ──────────────
  ///
  /// The field is private and has NO setter; the only way in is
  /// [rememberFoundingAnchor], which does not touch an anchor already
  /// set. A caller who forgets the rule thus cannot break it at all
  /// — were it a public field, the seven
  /// callers of `_setContactTrustAnchor` would each have their own chance to.
  Uint8List? _peerFoundingEd25519Pk;

  /// The founding pubkey of the other side, or `null` as long as none
  /// has been recorded. See [rememberFoundingAnchor].
  Uint8List? get peerFoundingEd25519Pk => _peerFoundingEd25519Pk;

  /// Records the founding pubkey of the other side ONCE.
  ///
  /// Return: whether THIS call set it. `false` means either
  /// "already set" (the normal case on every later call) or "no
  /// usable value" — neither is an error, but the reason why
  /// the method exists.
  bool rememberFoundingAnchor(Uint8List? pk) {
    if (_peerFoundingEd25519Pk != null) return false;
    if (pk == null || pk.length != 32) return false;
    _peerFoundingEd25519Pk = Uint8List.fromList(pk);
    return true;
  }

  /// [seedEpB64] as bytes, or `null` if the field is empty or not
  /// decodable.
  ///
  /// ONE decoder for this field, not several: all three writers
  /// (`qr_contact_screen.dart`, `deep_link_receiver.dart`,
  /// `home_screen.dart`) store URL-safe base64 WITHOUT padding.
  /// Raw `base64Decode` throws on it `Invalid length, must be multiple of
  /// four` — that was until S360 the silent total failure of first contact.
  /// `base64.normalize` pads and translates `-_` to `+/`.
  Uint8List? get seedEpBytes {
    final ep = seedEpB64;
    if (ep == null || ep.isEmpty) return null;
    try {
      final b = base64Decode(base64.normalize(ep));
      return b.length == 32 ? b : null;
    } catch (_) {
      return null;
    }
  }

  /// §15.5 field `ki` — `K_inv(i)` from the read-in ContactSeed
  /// (base64url without padding, 32 B).
  ///
  /// ── WHY IT HANGS ON THE CONTACT AND NOT ONLY IN THE CALL ────────────
  ///
  /// Without it there is no invitation line and thus no carrier for
  /// the contact request (§15.3.2). If it is only in the call, it is gone after
  /// a restart — and a `pending_outgoing` contact whose
  /// request never arrived could never be retried. The same
  /// reasoning as for [seedEpB64] next to it, out of the same necessity.
  ///
  /// `null` means "the seed carried no invitation": every seed of the
  /// 3.x line is like that, and the then `sendContactRequest` refused
  /// with a named reason instead of putting a request into the void. S389:
  /// the path no longer exists (S388-BAU-KONTAKT); on V4.2 the
  /// invitation card carries the code itself (§15.2, field `code`), and a record
  /// without it does not come about at all.
  String? seedKiB64;

  /// [seedKiB64] as bytes, or `null` if the field is empty, not
  /// decodable or not 32 B long.
  ///
  /// The same reasoning as for [seedEpBytes] next to it, and for the same
  /// reason in ONE place: the writers store URL-safe base64 WITHOUT
  /// padding, on which raw `base64Decode` throws with `Invalid length`.
  /// The length check is not cosmetic — §15.5: a
  /// `K_inv(i)` of wrong length would yield a different tag line than
  /// the issuer's, and the request would lie under a tag that nobody
  /// listens to.
  Uint8List? get seedKiBytes {
    final ki = seedKiB64;
    if (ki == null || ki.isEmpty) return null;
    try {
      final b = base64Decode(base64.normalize(ki));
      return b.length == 32 ? Uint8List.fromList(b) : null;
    } catch (_) {
      return null;
    }
  }

  /// §15.3.3 — under WHICH own invitation this request arrived.
  ///
  /// ── WHY THIS ATTRIBUTION EXISTS AT ALL ──────────────────────────────
  ///
  /// §15.3.3 demands it literally: "Every incoming request is shown
  /// attributed to the invitation (‚via invitation ‚conference' from
  /// Aug 3') — the tag family delivers the attribution for free. If a URI
  /// leaks, the issuer sees *which* invitation is flooding, and revokes
  /// exactly that one."
  ///
  /// ── AND WHY IT MUST BE PERSISTENT ───────────────────────────────────
  ///
  /// §15.4 lets the single-use invitation be revoked "after the first acceptance".
  /// Acceptance and arrival are, on the non-self-accepting
  /// paths, TWO points in time between which a restart may lie. An
  /// attribution kept only in memory would be gone afterwards, and the
  /// invitation would stay live although it was redeemed.
  ///
  /// ── WHAT IT EXPLICITLY IS NOT ───────────────────────────────────────
  ///
  /// **No proof of sender.** The tag derives from `K_inv(i)`, and in the
  /// class "published" everybody holds it (§15.3.1). It says "someone with
  /// this invitation", not "this person". Therefore it is never used in a
  /// trust decision; the pair designator stays empty on the
  /// invitation path (`v41_attach.dart`), and the verdict on the
  /// sender stays `skippedBootstrap`.
  ///
  /// `null` = the request did not come via an own invitation line
  /// (Speed receive, V3 legacy path, twin-sync takeover).
  int? viaInviteIndex;

  /// The generation `g_inv` for [viaInviteIndex] (§15.3.1).
  ///
  /// Without it the index is ambiguous after a bulk revocation: the
  /// counter keeps running across generations, but the harvest window
  /// keeps old generations open for the maximum TTL
  /// (`kInviteGenerationRetention`). A request from the previous
  /// generation must hit exactly ITS record on acceptance.
  int? viaInviteGeneration;

  /// §5.5b: node-IDs (hex, lowercase) of the seed peers imported from THIS
  /// contact's scanned ContactSeed. The First-CR-Mailbox fanout must deposit
  /// only on these — Arch §5.5b flow step 3: "The seed peers are those
  /// imported from the scanned ContactSeed ..., and protected seeds from
  /// unrelated older ContactSeeds must not [be used]." Without this list the
  /// fanout can only see the global `isProtectedSeed` flag, which is the
  /// union over every ContactSeed ever scanned.
  ///
  /// Empty for contacts created before this field existed (and for contacts
  /// that never came from a ContactSeed) — see the legacy fallback in
  /// `_seedPeerIdsForTarget`.
  List<String> seedPeerIdsHex;

  /// §8.3 — the stored trust anchor violated an invariant and must not be
  /// used. Set by the central anchor setter and by the load-time audit;
  /// cleared only by an explicitly confirmed re-anchor.
  ///
  /// Quarantine rather than deletion: an empty anchor is silently re-filled
  /// by the §8.1.1 "Restluecke A" branch from any incoming CR whose outer
  /// device signature verifies — and that signature is the sender's own.
  /// Deleting a corrupt anchor would therefore hand the next CR a free
  /// overwrite. A quarantined record blocks verification AND the silent
  /// re-fill until a human confirms.
  ///
  /// Background: in S280 a DhtRpc response mix-up wrote a node's OWN
  /// Ed25519 pubkey into a contact record. Every message from that contact
  /// then decrypted and died at the user-signature check, DELIVERY_RECEIPTs
  /// included — silently, for days.
  bool trustAnchorQuarantined;

  /// Human-readable reason for [trustAnchorQuarantined] (log + UI).
  String? trustAnchorQuarantineReason;

  /// §14.7.4: withhold this node's delivery status from this contact's UI.
  /// Purely local and unilateral — never negotiated (unlike everything in
  /// `ChatConfig`), never distributed as configuration; it rides as a bit on
  /// each outgoing DELIVERY_RECEIPT. Default false = disclose.
  bool withholdDeliveryStatus;

  /// §15.10 (proposal "contacts as fixed neighbours", D2 = a): this contact
  /// never takes a fixed neighbour seat (§5.2) — it forwards nothing for
  /// this node and does not learn when it sends or receives. A property of
  /// the contact, not a send mode (§3.3). Purely local: the mark travels
  /// nowhere; the service hands it to the delivery layer
  /// (`Contact.neverFixedNeighbour` in `mycelium/lib/memory_contact.dart`).
  /// Default false.
  bool neverFixedNeighbour;

  /// §17 principle, RL-7, D-69: "allow calls = disclose IP", per contact,
  /// on unless switched off, revocable. A call is the only place where two
  /// devices see each other's addresses; with the switch off this device
  /// neither calls the contact nor rings for it (`call_consent.dart`).
  /// Purely local: the mark travels nowhere (not in twin-sync Type 0, not
  /// in the recovery bundle). Stored only when off — a record without the
  /// field reads as on, so every 4.2 record written before the switch
  /// existed keeps its calls. Default true.
  bool callsAllowed;

  /// Re-verify lock (v4_2 "Contact verification and key-change detection";
  /// S405 finding A-4). Set when a key change makes a `verified`/`trusted`
  /// contact fall back to `unverified`: the level then stays `unverified`
  /// "until the user actively re-verifies" — an opened message does NOT
  /// lift it to `seen` meanwhile. Cleared only by the active verification
  /// ([CleonaService.setContactVerificationLevel]) or by a rotation whose
  /// level §14.4 retains. A contact that was only `seen` gets no lock.
  /// Purely local, persisted with the contact. Default false.
  bool reverifyRequired;

  /// Applies the key-change policy outcome [o] (`key_change_policy.dart`)
  /// to this contact: the new level, and the re-verify lock when a
  /// `verified`/`trusted` level fell back. A level §14.4 retained (both
  /// proofs present) lifts the lock again; any other outcome leaves it as
  /// it is (a locked contact stays locked through a further rotation).
  void applyKeyChange(KeyChangeOutcome o) {
    verificationLevel = o.newLevel;
    if (o.wasVerified) reverifyRequired = o.changed;
  }

  /// Returns localAlias if set, otherwise the contact's own displayName.
  String get effectiveName => localAlias ?? displayName;

  /// §15.7: this contact deleted their OWN identity — an `IDENTITY_DELETED`
  /// notice arrived under their key. The contact record is kept on purpose
  /// (name, picture, `effectiveName` all stay valid) so the conversation can
  /// keep showing who it was with; the UI layer is the one that must turn
  /// the conversation read-only and append the "(deleted)" suffix wherever
  /// this name or picture is rendered — this getter only names the state.
  ///
  /// Not to be confused with the user's OWN "delete contact" action
  /// (§15.9): that path removes the `ContactInfo` from the map entirely
  /// (`CleonaService.deleteContact`), so a record with `isDeleted == true`
  /// can only ever originate from the counterpart's own identity deletion.
  bool get isDeleted => status == 'deleted';

  ContactInfo({
    required this.nodeId,
    required String displayName,
    String? localAlias,
    this.ed25519Pk,
    this.mlDsaPk,
    this.x25519Pk,
    this.mlKemPk,
    required this.status,
    this.message,
    this.profilePictureBase64,
    this.pendingNameChange,
    this.acceptedAt,
    this.requestedAt,
    this.verificationLevel = 'unverified',
    Set<String>? deviceNodeIds,
    List<ContactDeviceSigKey>? deviceSigKeys,
    this.deviceSetSeq = -1,
    this.birthdayMonth,
    this.birthdayDay,
    this.birthdayYear,
    this.kemRotationAt,
    this.lastAckedAt,
    this.autoRepairAttempted = false,
    this.seedDeviceIdHex,
    this.seedDxkB64,
    this.seedDmkB64,
    this.seedEpB64,
    Uint8List? peerFoundingEd25519Pk,
    this.seedKiB64,
    this.viaInviteIndex,
    this.viaInviteGeneration,
    List<String>? seedPeerIdsHex,
    this.trustAnchorQuarantined = false,
    this.trustAnchorQuarantineReason,
    this.withholdDeliveryStatus = false,
    this.neverFixedNeighbour = false,
    this.callsAllowed = true,
    this.reverifyRequired = false,
  })  : _displayName = displayName,
        _localAlias = localAlias,
        deviceNodeIds = deviceNodeIds ?? {},
        deviceSigKeys = deviceSigKeys ?? [],
        // §15.2: the anchor comes in only via this one path and
        // is afterwards touched exclusively by [rememberFoundingAnchor]
        // — therefore directly onto the private field here, instead of making it
        // public.
        _peerFoundingEd25519Pk = (peerFoundingEd25519Pk != null &&
                peerFoundingEd25519Pk.length == 32)
            ? Uint8List.fromList(peerFoundingEd25519Pk)
            : null,
        seedPeerIdsHex = seedPeerIdsHex ?? [] {
    _registerContactName(displayName);
    _registerContactName(localAlias);
  }

  String get nodeIdHex => bytesToHex(nodeId);

  Map<String, dynamic> toJson() => {
        'nodeId': bytesToHex(nodeId),
        'displayName': displayName,
        if (localAlias != null) 'localAlias': localAlias,
        'ed25519Pk': ed25519Pk != null ? bytesToHex(ed25519Pk!) : null,
        'mlDsaPk': mlDsaPk != null ? bytesToHex(mlDsaPk!) : null,
        'x25519Pk': x25519Pk != null ? bytesToHex(x25519Pk!) : null,
        'mlKemPk': mlKemPk != null ? bytesToHex(mlKemPk!) : null,
        'status': status,
        'message': message,
        if (profilePictureBase64 != null) 'profilePicture': profilePictureBase64,
        if (pendingNameChange != null) 'pendingNameChange': pendingNameChange,
        if (acceptedAt != null) 'acceptedAt': acceptedAt!.millisecondsSinceEpoch,
        if (requestedAt != null) 'requestedAt': requestedAt!.millisecondsSinceEpoch,
        'verificationLevel': verificationLevel,
        if (deviceNodeIds.isNotEmpty) 'deviceNodeIds': deviceNodeIds.toList(),
        if (deviceSigKeys.isNotEmpty)
          'deviceSigKeys': deviceSigKeys.map((d) => d.toJson()).toList(),
        if (deviceSetSeq >= 0) 'deviceSetSeq': deviceSetSeq,
        if (birthdayMonth != null) 'birthdayMonth': birthdayMonth,
        if (birthdayDay != null) 'birthdayDay': birthdayDay,
        if (birthdayYear != null) 'birthdayYear': birthdayYear,
        if (kemRotationAt != null)
          'kemRotationAt': kemRotationAt!.millisecondsSinceEpoch,
        if (lastAckedAt != null) 'lastAckedAt': lastAckedAt!.millisecondsSinceEpoch,
        if (autoRepairAttempted) 'autoRepairAttempted': autoRepairAttempted,
        if (seedDeviceIdHex != null) 'seedDeviceIdHex': seedDeviceIdHex,
        if (seedDxkB64 != null) 'seedDxkB64': seedDxkB64,
        if (seedDmkB64 != null) 'seedDmkB64': seedDmkB64,
        if (seedEpB64 != null) 'seedEpB64': seedEpB64,
        // §15.2: the founding anchor MUST survive the restart. Kept only in
        // memory it would have to be guessed again after every start from
        // `ed25519Pk` — i.e. from the field that rotation
        // overwrites, and thus exactly the error it fixes.
        if (_peerFoundingEd25519Pk != null)
          'peerFoundingEd25519Pk': bytesToHex(_peerFoundingEd25519Pk!),
        if (seedKiB64 != null) 'seedKiB64': seedKiB64,
        if (viaInviteIndex != null) 'viaInviteIndex': viaInviteIndex,
        if (viaInviteGeneration != null)
          'viaInviteGeneration': viaInviteGeneration,
        if (seedPeerIdsHex.isNotEmpty) 'seedPeerIdsHex': seedPeerIdsHex,
        if (trustAnchorQuarantined) 'trustAnchorQuarantined': true,
        if (trustAnchorQuarantineReason != null)
          'trustAnchorQuarantineReason': trustAnchorQuarantineReason,
        if (withholdDeliveryStatus) 'withholdDeliveryStatus': true,
        if (neverFixedNeighbour) 'neverFixedNeighbour': true,
        if (!callsAllowed) 'callsAllowed': false,
        if (reverifyRequired) 'reverifyRequired': true,
      };

  static ContactInfo fromJson(Map<String, dynamic> json) => ContactInfo(
        nodeId: hexToBytes(json['nodeId'] as String),
        displayName: json['displayName'] as String? ?? '',
        localAlias: json['localAlias'] as String?,
        ed25519Pk: json['ed25519Pk'] != null
            ? hexToBytes(json['ed25519Pk'] as String)
            : null,
        mlDsaPk: json['mlDsaPk'] != null
            ? hexToBytes(json['mlDsaPk'] as String)
            : null,
        x25519Pk: json['x25519Pk'] != null
            ? hexToBytes(json['x25519Pk'] as String)
            : null,
        mlKemPk: json['mlKemPk'] != null
            ? hexToBytes(json['mlKemPk'] as String)
            : null,
        status: json['status'] as String? ?? 'pending',
        message: json['message'] as String?,
        profilePictureBase64: json['profilePicture'] as String?,
        pendingNameChange: json['pendingNameChange'] as String?,
        acceptedAt: json['acceptedAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['acceptedAt'] as int)
            : null,
        requestedAt: json['requestedAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['requestedAt'] as int)
            : null,
        verificationLevel: json['verificationLevel'] as String? ?? 'unverified',
        deviceNodeIds: json['deviceNodeIds'] != null
            ? (json['deviceNodeIds'] as List).cast<String>().toSet()
            : null,
        deviceSigKeys: json['deviceSigKeys'] != null
            ? (json['deviceSigKeys'] as List)
                .map((e) =>
                    ContactDeviceSigKey.fromJson(e as Map<String, dynamic>))
                .toList()
            : null,
        deviceSetSeq: json['deviceSetSeq'] as int? ?? -1,
        birthdayMonth: json['birthdayMonth'] as int?,
        birthdayDay: json['birthdayDay'] as int?,
        birthdayYear: json['birthdayYear'] as int?,
        kemRotationAt: json['kemRotationAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['kemRotationAt'] as int)
            : null,
        lastAckedAt: json['lastAckedAt'] != null
            ? DateTime.fromMillisecondsSinceEpoch(json['lastAckedAt'] as int)
            : null,
        autoRepairAttempted: (json['autoRepairAttempted'] as bool?) ?? false,
        seedDeviceIdHex: json['seedDeviceIdHex'] as String?,
        seedDxkB64: json['seedDxkB64'] as String?,
        seedDmkB64: json['seedDmkB64'] as String?,
        seedEpB64: json['seedEpB64'] as String?,
        peerFoundingEd25519Pk: json['peerFoundingEd25519Pk'] != null
            ? hexToBytes(json['peerFoundingEd25519Pk'] as String)
            : null,
        seedKiB64: json['seedKiB64'] as String?,
        viaInviteIndex: json['viaInviteIndex'] as int?,
        viaInviteGeneration: json['viaInviteGeneration'] as int?,
        seedPeerIdsHex: json['seedPeerIdsHex'] != null
            ? (json['seedPeerIdsHex'] as List).cast<String>().toList()
            : null,
        trustAnchorQuarantined:
            json['trustAnchorQuarantined'] as bool? ?? false,
        trustAnchorQuarantineReason:
            json['trustAnchorQuarantineReason'] as String?,
        withholdDeliveryStatus:
            json['withholdDeliveryStatus'] as bool? ?? false,
        neverFixedNeighbour: json['neverFixedNeighbour'] as bool? ?? false,
        callsAllowed: json['callsAllowed'] as bool? ?? true,
        reverifyRequired: json['reverifyRequired'] as bool? ?? false,
      );
}

/// §13.0, §14.6.1 (D-40; S449 E-10/E-12 way a): where a device stands in
/// the adding of a further device.
///
/// On a fresh install from the words: [searching] until the bundle is found
/// (search only, no own post, D-40); [waiting] after it found a bundle of
/// format 7 or later and laid its request — "waiting for your other device";
/// [noWindow] — since S449 it means **older version**: the bundle is of an
/// earlier 4.2 version (format 5 of 4.2.8/4.2.9), no request is laid, the
/// other device must be updated first (the name stays until the interface
/// of package P-D is rebuilt); [rejected] — the living device refused the
/// request because the user has five devices (§14.8); [recovering] once the
/// user chose recovery or the lock-out from the waiting device explicitly
/// (D-40). [none] on every ordinary device.
enum EnrolmentPhase { none, searching, waiting, noWindow, rejected, recovering }

/// §14.6.1 step 4 (S449): a device that joined the user's set — shown on
/// every own device as "New device ‹name› (platform) has joined" with
/// "Lock out" until the user dismisses it.
class EnrolmentJoinedView {
  final String deviceIdHex;
  final String deviceName;
  final String platform;
  final DateTime joinedAt;

  const EnrolmentJoinedView({
    required this.deviceIdHex,
    required this.deviceName,
    required this.platform,
    required this.joinedAt,
  });

  Map<String, dynamic> toJson() => {
        'deviceId': deviceIdHex,
        'deviceName': deviceName,
        'platform': platform,
        'joinedAt': joinedAt.millisecondsSinceEpoch,
      };

  static EnrolmentJoinedView fromJson(Map<String, dynamic> j) =>
      EnrolmentJoinedView(
        deviceIdHex: j['deviceId'] as String? ?? '',
        deviceName: j['deviceName'] as String? ?? '',
        platform: j['platform'] as String? ?? '',
        joinedAt:
            DateTime.fromMillisecondsSinceEpoch(j['joinedAt'] as int? ?? 0),
      );
}

/// The enrolment as the interface shows it — one value, across IPC as JSON.
class EnrolmentView {
  /// Always `true` since S449 (no lock, D-123 is a release condition). Stays
  /// only until the interface of package P-D no longer reads it.
  final bool available;
  final EnrolmentPhase phase;

  /// Always `null` since S449 — there is no window. Stays only until the
  /// interface of package P-D no longer reads it.
  final DateTime? windowUntil;

  /// When the found bundle was laid.
  final DateTime? bundleAt;

  /// Always empty since S449 — nothing waits for a decision of the user.
  /// Stays only until the interface of package P-D no longer reads it.
  final List<EnrolmentRequestView> requests;

  /// §14.4 (D-109): requests held on this device while a lock-out waits for
  /// its quorum — handed over without the user once it is decided.
  final List<EnrolmentRequestView> held;

  /// §14.6.1 step 4: devices that joined and whose notice the user has not
  /// dismissed (`enrolment_joined_seen`), oldest first.
  final List<EnrolmentJoinedView> joined;

  /// D-108: the name of the device last refused on this device because its
  /// request is of the earlier form (4.2.3–4.2.6) — "update it first".
  final String? refusedOlderForm;

  /// New device: the bundle found is of an earlier 4.2 version — the other
  /// device must be updated first, or the user locks it out.
  bool get olderVersion => phase == EnrolmentPhase.noWindow;

  /// New device: the living device refused it — the user has five devices.
  bool get refusedHere => phase == EnrolmentPhase.rejected;

  /// §13.7: the derivation run for the identities of the words is open on
  /// this device, and how many identities it carries so far.
  final bool identityRunOpen;
  final int identityRunFound;

  /// §14.6.1 step 2, §14.8 (D-99): the name of the device last refused on
  /// this device because the user has five devices already; `null`
  /// otherwise (cleared by the next addition).
  final String? refusedAtCap;

  /// §13.3.2, §13.3.4: when copies of this identity's bundle were last seen
  /// whose chains fork — another install of the words with other keys.
  final DateTime? forkSeenAt;

  /// §13.3.4 (D-103): identities this device removed because a recovery on
  /// another device retired it — name and when.
  final List<({String name, DateTime at})> retired;

  /// §14.6.3 (D-107): another own device changed this identity's keys and
  /// this device found no key package for it — it was offline too long and
  /// must be enrolled again. Nothing was deleted.
  final bool offlineTooLong;

  const EnrolmentView({
    this.available = true,
    this.phase = EnrolmentPhase.none,
    this.windowUntil,
    this.bundleAt,
    this.requests = const [],
    this.held = const [],
    this.joined = const [],
    this.refusedOlderForm,
    this.identityRunOpen = false,
    this.identityRunFound = 0,
    this.refusedAtCap,
    this.forkSeenAt,
    this.retired = const [],
    this.offlineTooLong = false,
  });

  Map<String, dynamic> toJson() => {
        'available': available,
        if (offlineTooLong) 'offlineTooLong': true,
        'phase': phase.name,
        if (windowUntil != null) 'windowUntil': windowUntil!.millisecondsSinceEpoch,
        if (bundleAt != null) 'bundleAt': bundleAt!.millisecondsSinceEpoch,
        'requests': [for (final r in requests) r.toJson()],
        if (held.isNotEmpty) 'held': [for (final r in held) r.toJson()],
        if (joined.isNotEmpty) 'joined': [for (final r in joined) r.toJson()],
        if (refusedOlderForm != null) 'refusedOlderForm': refusedOlderForm,
        if (identityRunOpen) 'identityRunOpen': true,
        if (identityRunOpen) 'identityRunFound': identityRunFound,
        if (refusedAtCap != null) 'refusedAtCap': refusedAtCap,
        if (forkSeenAt != null) 'forkSeenAt': forkSeenAt!.millisecondsSinceEpoch,
        if (retired.isNotEmpty)
          'retired': [
            for (final r in retired)
              {'name': r.name, 'at': r.at.millisecondsSinceEpoch}
          ],
      };

  static EnrolmentView fromJson(Map<String, dynamic> j) => EnrolmentView(
        available: j['available'] as bool? ?? true,
        phase: EnrolmentPhase.values.firstWhere(
            (p) => p.name == j['phase'], orElse: () => EnrolmentPhase.none),
        windowUntil: j['windowUntil'] == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(j['windowUntil'] as int),
        bundleAt: j['bundleAt'] == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(j['bundleAt'] as int),
        requests: [
          for (final r in (j['requests'] as List? ?? const []))
            if (r is Map) EnrolmentRequestView.fromJson(r.cast<String, dynamic>())
        ],
        held: [
          for (final r in (j['held'] as List? ?? const []))
            if (r is Map) EnrolmentRequestView.fromJson(r.cast<String, dynamic>())
        ],
        joined: [
          for (final r in (j['joined'] as List? ?? const []))
            if (r is Map) EnrolmentJoinedView.fromJson(r.cast<String, dynamic>())
        ],
        refusedOlderForm: j['refusedOlderForm'] as String?,
        identityRunOpen: j['identityRunOpen'] as bool? ?? false,
        identityRunFound: j['identityRunFound'] as int? ?? 0,
        refusedAtCap: j['refusedAtCap'] as String?,
        offlineTooLong: j['offlineTooLong'] as bool? ?? false,
        forkSeenAt: j['forkSeenAt'] == null
            ? null
            : DateTime.fromMillisecondsSinceEpoch(j['forkSeenAt'] as int),
        retired: [
          for (final r in (j['retired'] as List? ?? const []))
            if (r is Map && r['at'] is int)
              (
                name: r['name'] as String? ?? '',
                at: DateTime.fromMillisecondsSinceEpoch(r['at'] as int),
              )
        ],
      );
}

/// The distress call as the interface shows it (v4_2 §13.4.3, §13.4.4;
/// D-160, S448 Notruf P5). In `IpcClient` from the `get_state` snapshot.
class DistressView {
  /// The recovering device: its call was sent and is valid until then
  /// ("Notruf gesendet, gültig bis …"); `null` when none lives.
  final DateTime? sentValidUntil;

  /// The recovering device: the contacts whose request carries the pair
  /// secret — "[Name] was in contact with you"; taken only on the user's act.
  final List<({String contactHex, String name})> returning;

  /// F-3 a: a device of the identity saw a call of its own identity — the 24
  /// words were entered elsewhere. When; `null` when none or read.
  final DateTime? ownWordsAt;

  /// The contact side, step 5 of §13.4.4: a call of a contact that the user
  /// decides, with the warning of §15.8. [wasVerified]: the contact was
  /// verified before the warning reset its level.
  final List<({String contactHex, String name, String callHex, bool wasVerified})>
      asking;

  /// F-4 b: a contact the recovering device took back is named by the
  /// member list of a group or private channel this identity owns or
  /// administers — "Add [name] back to [group]"; nothing is sent without a tap.
  final List<
      ({
        String groupHex,
        String groupName,
        String contactHex,
        String name,
        bool channel
      })> addBack;

  const DistressView({
    this.sentValidUntil,
    this.returning = const [],
    this.ownWordsAt,
    this.asking = const [],
    this.addBack = const [],
  });

  bool get isEmpty =>
      sentValidUntil == null &&
      returning.isEmpty &&
      ownWordsAt == null &&
      asking.isEmpty &&
      addBack.isEmpty;

  Map<String, dynamic> toJson() => {
        if (sentValidUntil != null)
          'sentValidUntil': sentValidUntil!.millisecondsSinceEpoch,
        if (returning.isNotEmpty)
          'returning': [
            for (final r in returning) {'c': r.contactHex, 'n': r.name}
          ],
        if (ownWordsAt != null) 'ownWordsAt': ownWordsAt!.millisecondsSinceEpoch,
        if (asking.isNotEmpty)
          'asking': [
            for (final a in asking)
              {'c': a.contactHex, 'n': a.name, 'h': a.callHex, 'v': a.wasVerified}
          ],
        if (addBack.isNotEmpty)
          'addBack': [
            for (final s in addBack)
              {
                'g': s.groupHex,
                'gn': s.groupName,
                'c': s.contactHex,
                'n': s.name,
                'ch': s.channel
              }
          ],
      };

  static DistressView fromJson(Map<String, dynamic> j) {
    DateTime? at(Object? v) =>
        v is int ? DateTime.fromMillisecondsSinceEpoch(v) : null;
    List<Map> rows(Object? v) => [for (final r in (v as List? ?? const [])) if (r is Map) r];
    return DistressView(
      sentValidUntil: at(j['sentValidUntil']),
      returning: [
        for (final r in rows(j['returning']))
          (contactHex: r['c'] as String? ?? '', name: r['n'] as String? ?? '')
      ],
      ownWordsAt: at(j['ownWordsAt']),
      asking: [
        for (final r in rows(j['asking']))
          (
            contactHex: r['c'] as String? ?? '',
            name: r['n'] as String? ?? '',
            callHex: r['h'] as String? ?? '',
            wasVerified: r['v'] as bool? ?? false,
          )
      ],
      addBack: [
        for (final r in rows(j['addBack']))
          (
            groupHex: r['g'] as String? ?? '',
            groupName: r['gn'] as String? ?? '',
            contactHex: r['c'] as String? ?? '',
            name: r['n'] as String? ?? '',
            channel: r['ch'] as bool? ?? false,
          )
      ],
    );
  }
}

/// One device of the user as Settings → Devices shows it (§14.9.2, D-99).
class UserDeviceView {
  final String deviceName;
  final String platform;
  final bool isThisDevice;
  final DateTime lastSeen;

  /// The names of the user's identities this device does not carry yet.
  final List<String> lacks;

  /// The device sent an identity list (§14.7 Type 23): it waits for one
  /// that names the missing identities. `false`: an earlier version that
  /// does not take identities over.
  final bool sentList;

  /// The DeviceIDs this device has in the sets of the user's identities.
  final List<String> deviceIds;

  const UserDeviceView({
    required this.deviceName,
    required this.platform,
    required this.isThisDevice,
    required this.lastSeen,
    this.lacks = const [],
    this.sentList = false,
    this.deviceIds = const [],
  });

  Map<String, dynamic> toJson() => {
        'name': deviceName,
        'platform': platform,
        'this': isThisDevice,
        'lastSeen': lastSeen.millisecondsSinceEpoch,
        if (lacks.isNotEmpty) 'lacks': lacks,
        if (sentList) 'sentList': true,
        'ids': deviceIds,
      };

  static UserDeviceView fromJson(Map<String, dynamic> j) => UserDeviceView(
        deviceName: j['name'] as String? ?? '',
        platform: j['platform'] as String? ?? '',
        isThisDevice: j['this'] as bool? ?? false,
        lastSeen:
            DateTime.fromMillisecondsSinceEpoch(j['lastSeen'] as int? ?? 0),
        lacks: [for (final n in (j['lacks'] as List? ?? const [])) '$n'],
        sentList: j['sentList'] as bool? ?? false,
        deviceIds: [for (final i in (j['ids'] as List? ?? const [])) '$i'],
      );
}

/// The devices of the user and the backup in the network of each identity
/// (§14.9.2, §13.3.4, D-99) — one value for all identities, across IPC as
/// JSON.
class UserDevicesView {
  final List<UserDeviceView> devices;

  /// Per identity: its name and until when its bundle lies with its holders
  /// (`null`: none known).
  final List<({String name, DateTime? validUntil})> backups;

  const UserDevicesView({this.devices = const [], this.backups = const []});

  Map<String, dynamic> toJson() => {
        'devices': [for (final d in devices) d.toJson()],
        'backups': [
          for (final b in backups)
            {'name': b.name, 'until': b.validUntil?.millisecondsSinceEpoch}
        ],
      };

  static UserDevicesView fromJson(Map<String, dynamic> j) => UserDevicesView(
        devices: [
          for (final d in (j['devices'] as List? ?? const []))
            if (d is Map) UserDeviceView.fromJson(d.cast<String, dynamic>())
        ],
        backups: [
          for (final b in (j['backups'] as List? ?? const []))
            if (b is Map)
              (
                name: b['name'] as String? ?? '',
                validUntil: b['until'] is int
                    ? DateTime.fromMillisecondsSinceEpoch(b['until'] as int)
                    : null,
              )
        ],
      );
}

/// One enrolment request as the Requests tab shows it (§14.6.1 step 3):
/// name, platform and DeviceID of the new device, and when it came.
class EnrolmentRequestView {
  final String requestIdHex;
  final String deviceName;
  final String platform;
  final String deviceIdHex;
  final DateTime receivedAt;

  /// D-108 (§14.6.1): the request is of the earlier form (a new device on
  /// 4.2.3–4.2.6, no device signing keys) — it cannot be accepted; the tab
  /// says "update it first, then pair again".
  final bool olderVersion;

  const EnrolmentRequestView({
    required this.requestIdHex,
    required this.deviceName,
    required this.platform,
    required this.deviceIdHex,
    required this.receivedAt,
    this.olderVersion = false,
  });

  Map<String, dynamic> toJson() => {
        'requestId': requestIdHex,
        'deviceName': deviceName,
        'platform': platform,
        'deviceId': deviceIdHex,
        'receivedAt': receivedAt.millisecondsSinceEpoch,
        if (olderVersion) 'olderVersion': true,
      };

  static EnrolmentRequestView fromJson(Map<String, dynamic> j) =>
      EnrolmentRequestView(
        requestIdHex: j['requestId'] as String? ?? '',
        deviceName: j['deviceName'] as String? ?? '',
        platform: j['platform'] as String? ?? '',
        deviceIdHex: j['deviceId'] as String? ?? '',
        receivedAt:
            DateTime.fromMillisecondsSinceEpoch(j['receivedAt'] as int? ?? 0),
        olderVersion: j['olderVersion'] == true,
      );
}

/// Multi-Device (§26): represents a twin device running the same identity.
class DeviceRecord {
  final String deviceId; // UUID hex string, generated once on first launch
  String deviceName;     // OS hostname by default, user-editable
  String platform;       // android, ios, linux, windows, macos
  final DateTime firstSeen;
  DateTime lastSeen;
  bool isThisDevice;
  /// §26 Phase 4: routing-level node ID for this device (from IdentityContext.deviceNodeId).
  String? deviceNodeIdHex;
  /// §14.7 (D-46): where another own device is reachable, as its last
  /// own-line deposit named it — its fixed neighbours and its segment
  /// addresses, each in the delivery layer's wire form (`ownWhereWire`),
  /// hex. `null` until such a deposit arrived. Kept so that a restart still
  /// knows where to mirror a call signal.
  String? whereNeighboursHex;
  String? whereSegmentHex;

  /// §14.7 Type 23 (D-99): the identity list this device sent last — per
  /// HD index (as a string) the DeviceID it carries there, `''` for an index
  /// it lists as deleted. `null` until it sent one: an earlier 4.2 version
  /// never does, and is then never entered into a new identity's set.
  Map<String, String>? identitySet;

  /// The device KEM public key (X25519, hex) its enrolment request named —
  /// the one the device holds for THIS identity (§4.4.2, D-106); a device is
  /// counted across identities by its DeviceID and [nodeOfDeviceHex], not by
  /// this key (§14.8, D-99).
  String? deviceKemHex;

  /// §14.9.1 "Device public keys" (S414): the rest of the device's public
  /// keys of §4.4.2 — the ML-KEM-768 key beside [deviceKemHex], and the
  /// device signing keys (Ed25519 + ML-DSA-65). Taken from the enrolment
  /// request (§14.6.1 step 2) or from Type 9; `null` where neither named
  /// them (a request of the earlier form). A key package (Type 16) is sealed
  /// against the KEM keys named here, a countersignature (Type 13) verifies
  /// against the signing keys named here — the keys this identity's device
  /// set names (D-101).
  String? deviceMlKemHex;
  String? deviceSigEd25519Hex;
  String? deviceSigMlDsaHex;

  /// The node identifier of the device (§4.1, D-106): one for all its
  /// identities, learned from its identity list (§14.7 Type 23 `node`) or,
  /// for this device, from the device-wide key. It recognises one device
  /// across identities — [deviceNodeIdHex] and the device keys differ per
  /// identity — and stays among the own devices: it is kept in the stored
  /// set (and so in a handover, §14.6.2), never in Type 9 or in anything a
  /// contact receives.
  String? nodeOfDeviceHex;

  /// When [deviceName] was last changed by a Type 10 (or by a rename on this
  /// device), by the clock of the device that sent it (the twin-sync
  /// envelope's `timestamp`, field 3, on the wire since 4.2.0); 0 = no rename
  /// yet. §14.9.1 (S457 SF-1, owner E-8): the Type 9 that first enters a
  /// device sets its name, afterwards only a Type 10 changes it, and of two
  /// the later wins — since D-168 every twin sync also arrives later from
  /// the post box. Stored only; an earlier 4.2 version ignores the key.
  int nameAtMs;

  /// Whether this entry names all four device public keys.
  bool get namesDeviceKeys =>
      deviceKemHex != null &&
      deviceMlKemHex != null &&
      deviceSigEd25519Hex != null &&
      deviceSigMlDsaHex != null;

  DeviceRecord({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.firstSeen,
    required this.lastSeen,
    this.isThisDevice = false,
    this.deviceNodeIdHex,
    this.whereNeighboursHex,
    this.whereSegmentHex,
    this.identitySet,
    this.deviceKemHex,
    this.deviceMlKemHex,
    this.deviceSigEd25519Hex,
    this.deviceSigMlDsaHex,
    this.nodeOfDeviceHex,
    this.nameAtMs = 0,
  });

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'platform': platform,
        'firstSeen': firstSeen.millisecondsSinceEpoch,
        'lastSeen': lastSeen.millisecondsSinceEpoch,
        'isThisDevice': isThisDevice,
        if (deviceNodeIdHex != null) 'deviceNodeIdHex': deviceNodeIdHex,
        if (whereNeighboursHex != null) 'whereNeighbours': whereNeighboursHex,
        if (whereSegmentHex != null) 'whereSegment': whereSegmentHex,
        if (identitySet != null) 'identitySet': identitySet,
        if (deviceKemHex != null) 'deviceKem': deviceKemHex,
        if (deviceMlKemHex != null) 'deviceMlKem': deviceMlKemHex,
        if (deviceSigEd25519Hex != null) 'deviceSigEd25519': deviceSigEd25519Hex,
        if (deviceSigMlDsaHex != null) 'deviceSigMlDsa': deviceSigMlDsaHex,
        if (nodeOfDeviceHex != null) 'node': nodeOfDeviceHex,
        if (nameAtMs != 0) 'nameAtMs': nameAtMs,
      };

  static Map<String, String>? _identitySetOf(Object? v) => v is Map
      ? {for (final e in v.entries) '${e.key}': '${e.value}'}
      : null;

  static DeviceRecord fromJson(Map<String, dynamic> json) => DeviceRecord(
        deviceId: json['deviceId'] as String,
        deviceName: json['deviceName'] as String? ?? 'Unknown',
        platform: json['platform'] as String? ?? 'unknown',
        firstSeen: DateTime.fromMillisecondsSinceEpoch(json['firstSeen'] as int? ?? 0),
        lastSeen: DateTime.fromMillisecondsSinceEpoch(json['lastSeen'] as int? ?? 0),
        isThisDevice: json['isThisDevice'] as bool? ?? false,
        deviceNodeIdHex: json['deviceNodeIdHex'] as String?,
        whereNeighboursHex: json['whereNeighbours'] as String?,
        whereSegmentHex: json['whereSegment'] as String?,
        identitySet: _identitySetOf(json['identitySet']),
        deviceKemHex: json['deviceKem'] as String?,
        deviceMlKemHex: json['deviceMlKem'] as String?,
        deviceSigEd25519Hex: json['deviceSigEd25519'] as String?,
        deviceSigMlDsaHex: json['deviceSigMlDsa'] as String?,
        nodeOfDeviceHex: json['node'] as String?,
        nameAtMs: (json['nameAtMs'] as num?)?.toInt() ?? 0,
      );
}

// ── Calendar (§23) ─────────────────────────────────────────────────────

/// Event category for calendar events.
enum EventCategory { appointment, task, birthday, reminder, meeting }

/// Free/Busy visibility level (per-contact configurable).
enum FreeBusyLevel { full, timeOnly, hidden }

/// RSVP response status.
enum RsvpStatus { accepted, declined, tentative, proposeNewTime }

/// A calendar event (§23.2.1).
class CalendarEvent {
  final String eventId;          // UUID hex
  final String identityId;       // Which identity owns this event
  String title;
  String? description;
  String? location;
  int startTime;                 // Unix milliseconds
  int endTime;                   // Unix milliseconds
  bool allDay;
  String timeZone;               // IANA timezone

  // Recurrence (RRULE-compatible)
  String? recurrenceRule;        // RFC 5545 RRULE format
  List<int> recurrenceExceptions; // Excluded dates as Unix ms

  // Categorization
  EventCategory category;
  int? color;                    // ARGB for visual grouping
  List<String> tags;

  // Task-specific fields
  bool taskCompleted;
  int? taskDueDate;              // Unix ms deadline
  int taskPriority;              // 0=none, 1=low, 2=medium, 3=high

  // Birthday-specific fields
  String? birthdayContactId;     // Linked contact's node ID hex
  int? birthdayYear;             // Birth year for age calculation

  // Participants: either individual contacts OR a group (not both)
  List<String> attendeeNodeIds;  // Individual contact node IDs (hex)
  String? groupId;               // Linked group/channel ID hex
  bool hasCall;

  // Reminders (minutes before event)
  List<int> reminders;

  // Free/Busy visibility control
  FreeBusyLevel freeBusyVisibility;
  Map<String, FreeBusyLevel> visibilityOverrides; // nodeIdHex → level

  // RSVP state (for received invites)
  Map<String, RsvpStatus> rsvpResponses; // nodeIdHex → status

  // Metadata
  int createdAt;                 // Unix ms
  int updatedAt;                 // Unix ms
  String createdBy;              // Node ID hex of creator
  bool cancelled;

  /// §18.1.3 rule 2: the `updatedAt` of the last `CALENDAR_UPDATE` taken
  /// from the creator, on the creator's clock. 0 = none taken yet (the
  /// invitation carries no such value). [updatedAt] cannot serve as the
  /// "locally stored state": it is the local change mark the external sync
  /// compares, and a local answer moves it.
  int creatorUpdatedAt;

  CalendarEvent({
    required this.eventId,
    required this.identityId,
    required this.title,
    this.description,
    this.location,
    required this.startTime,
    required this.endTime,
    this.allDay = false,
    this.timeZone = 'UTC',
    this.recurrenceRule,
    List<int>? recurrenceExceptions,
    this.category = EventCategory.appointment,
    this.color,
    List<String>? tags,
    this.taskCompleted = false,
    this.taskDueDate,
    this.taskPriority = 0,
    this.birthdayContactId,
    this.birthdayYear,
    List<String>? attendeeNodeIds,
    this.groupId,
    this.hasCall = false,
    List<int>? reminders,
    this.freeBusyVisibility = FreeBusyLevel.timeOnly,
    Map<String, FreeBusyLevel>? visibilityOverrides,
    Map<String, RsvpStatus>? rsvpResponses,
    int? createdAt,
    int? updatedAt,
    required this.createdBy,
    this.cancelled = false,
    this.creatorUpdatedAt = 0,
  })  : attendeeNodeIds = attendeeNodeIds ?? [],
        recurrenceExceptions = recurrenceExceptions ?? [],
        tags = tags ?? [],
        reminders = reminders ?? [15],
        visibilityOverrides = visibilityOverrides ?? {},
        rsvpResponses = rsvpResponses ?? {},
        createdAt = createdAt ?? DateTime.now().millisecondsSinceEpoch,
        updatedAt = updatedAt ?? DateTime.now().millisecondsSinceEpoch;

  Map<String, dynamic> toJson() => {
        'eventId': eventId,
        'identityId': identityId,
        'title': title,
        if (description != null) 'description': description,
        if (location != null) 'location': location,
        'startTime': startTime,
        'endTime': endTime,
        'allDay': allDay,
        'timeZone': timeZone,
        if (recurrenceRule != null) 'recurrenceRule': recurrenceRule,
        if (recurrenceExceptions.isNotEmpty) 'recurrenceExceptions': recurrenceExceptions,
        'category': category.index,
        if (color != null) 'color': color,
        if (tags.isNotEmpty) 'tags': tags,
        'taskCompleted': taskCompleted,
        if (taskDueDate != null) 'taskDueDate': taskDueDate,
        'taskPriority': taskPriority,
        if (birthdayContactId != null) 'birthdayContactId': birthdayContactId,
        if (birthdayYear != null) 'birthdayYear': birthdayYear,
        if (attendeeNodeIds.isNotEmpty) 'attendeeNodeIds': attendeeNodeIds,
        if (groupId != null) 'groupId': groupId,
        'hasCall': hasCall,
        'reminders': reminders,
        'freeBusyVisibility': freeBusyVisibility.index,
        if (visibilityOverrides.isNotEmpty)
          'visibilityOverrides': visibilityOverrides.map((k, v) => MapEntry(k, v.index)),
        if (rsvpResponses.isNotEmpty)
          'rsvpResponses': rsvpResponses.map((k, v) => MapEntry(k, v.index)),
        'createdAt': createdAt,
        'updatedAt': updatedAt,
        'createdBy': createdBy,
        'cancelled': cancelled,
        if (creatorUpdatedAt > 0) 'creatorUpdatedAt': creatorUpdatedAt,
      };

  static CalendarEvent fromJson(Map<String, dynamic> json) => CalendarEvent(
        eventId: json['eventId'] as String,
        identityId: json['identityId'] as String? ?? '',
        title: json['title'] as String? ?? '',
        description: json['description'] as String?,
        location: json['location'] as String?,
        startTime: json['startTime'] as int? ?? 0,
        endTime: json['endTime'] as int? ?? 0,
        allDay: json['allDay'] as bool? ?? false,
        timeZone: json['timeZone'] as String? ?? 'UTC',
        recurrenceRule: json['recurrenceRule'] as String?,
        recurrenceExceptions: (json['recurrenceExceptions'] as List?)?.cast<int>(),
        category: EventCategory.values[json['category'] as int? ?? 0],
        color: json['color'] as int?,
        tags: (json['tags'] as List?)?.cast<String>(),
        taskCompleted: json['taskCompleted'] as bool? ?? false,
        taskDueDate: json['taskDueDate'] as int?,
        taskPriority: json['taskPriority'] as int? ?? 0,
        birthdayContactId: json['birthdayContactId'] as String?,
        birthdayYear: json['birthdayYear'] as int?,
        attendeeNodeIds: (json['attendeeNodeIds'] as List?)?.cast<String>(),
        groupId: json['groupId'] as String?,
        hasCall: json['hasCall'] as bool? ?? false,
        reminders: (json['reminders'] as List?)?.cast<int>(),
        freeBusyVisibility: FreeBusyLevel.values[json['freeBusyVisibility'] as int? ?? 1],
        visibilityOverrides: (json['visibilityOverrides'] as Map?)?.map(
            (k, v) => MapEntry(k as String, FreeBusyLevel.values[v as int])),
        rsvpResponses: (json['rsvpResponses'] as Map?)?.map(
            (k, v) => MapEntry(k as String, RsvpStatus.values[v as int])),
        createdAt: json['createdAt'] as int?,
        updatedAt: json['updatedAt'] as int?,
        createdBy: json['createdBy'] as String? ?? '',
        cancelled: json['cancelled'] as bool? ?? false,
        creatorUpdatedAt: json['creatorUpdatedAt'] as int? ?? 0,
      );
}

/// Free/Busy settings for a single identity.
class FreeBusySettings {
  FreeBusyLevel defaultLevel;
  Map<String, FreeBusyLevel> contactOverrides; // nodeIdHex → level

  /// Contacts this identity released Free/Busy for (§18.1.5 item 1) — each
  /// keeps a Free/Busy copy of this calendar. Empty by default: nothing is
  /// released until the user releases it.
  Set<String> released;

  FreeBusySettings({
    this.defaultLevel = FreeBusyLevel.timeOnly,
    Map<String, FreeBusyLevel>? contactOverrides,
    Set<String>? released,
  })  : contactOverrides = contactOverrides ?? {},
        released = released ?? {};

  Map<String, dynamic> toJson() => {
        'defaultLevel': defaultLevel.index,
        if (contactOverrides.isNotEmpty)
          'contactOverrides': contactOverrides.map((k, v) => MapEntry(k, v.index)),
        if (released.isNotEmpty) 'released': released.toList()..sort(),
      };

  static FreeBusySettings fromJson(Map<String, dynamic> json) => FreeBusySettings(
        defaultLevel: FreeBusyLevel.values[json['defaultLevel'] as int? ?? 1],
        contactOverrides: (json['contactOverrides'] as Map?)?.map(
            (k, v) => MapEntry(k as String, FreeBusyLevel.values[v as int])),
        released: {
          for (final h in (json['released'] as List? ?? const [])) h as String,
        },
      );
}

// ── Polls & Voting (§24) ────────────────────────────────────────────────

enum PollType { singleChoice, multipleChoice, datePoll, scale, freeText }

enum DateAvailability { yes, no, maybe }

/// A single option within a poll.
class PollOption {
  final int optionId;
  final String label;
  final int? dateStart; // Unix ms, DATE_POLL only
  final int? dateEnd;   // Unix ms, DATE_POLL only

  PollOption({
    required this.optionId,
    required this.label,
    this.dateStart,
    this.dateEnd,
  });

  Map<String, dynamic> toJson() => {
        'optionId': optionId,
        'label': label,
        if (dateStart != null) 'dateStart': dateStart,
        if (dateEnd != null) 'dateEnd': dateEnd,
      };

  static PollOption fromJson(Map<String, dynamic> json) => PollOption(
        optionId: json['optionId'] as int,
        label: json['label'] as String? ?? '',
        dateStart: json['dateStart'] as int?,
        dateEnd: json['dateEnd'] as int?,
      );
}

/// Poll configuration (§24.2.1 PollSettings).
class PollSettings {
  bool anonymous;
  int deadline; // 0 = no deadline
  bool allowVoteChange;
  bool showResultsBeforeClose;
  int maxChoices; // 0 = unlimited
  int scaleMin;
  int scaleMax;
  // §18.3.3 POLL-4: no "members only" setting — it had no checkable
  // denominator and was never enforced (owner 14.10.2026: removed).

  PollSettings({
    this.anonymous = false,
    this.deadline = 0,
    this.allowVoteChange = true,
    this.showResultsBeforeClose = true,
    this.maxChoices = 0,
    this.scaleMin = 1,
    this.scaleMax = 5,
  });

  Map<String, dynamic> toJson() => {
        'anonymous': anonymous,
        'deadline': deadline,
        'allowVoteChange': allowVoteChange,
        'showResultsBeforeClose': showResultsBeforeClose,
        'maxChoices': maxChoices,
        'scaleMin': scaleMin,
        'scaleMax': scaleMax,
      };

  static PollSettings fromJson(Map<String, dynamic> json) => PollSettings(
        anonymous: json['anonymous'] as bool? ?? false,
        deadline: json['deadline'] as int? ?? 0,
        allowVoteChange: json['allowVoteChange'] as bool? ?? true,
        showResultsBeforeClose:
            json['showResultsBeforeClose'] as bool? ?? true,
        maxChoices: json['maxChoices'] as int? ?? 0,
        scaleMin: json['scaleMin'] as int? ?? 1,
        scaleMax: json['scaleMax'] as int? ?? 5,
      );
}

/// A recorded individual vote (non-anonymous).
class PollVoteRecord {
  final String pollId;
  final String voterIdHex; // For anonymous polls: hex of key image
  String voterName;
  List<int> selectedOptions;
  Map<int, DateAvailability> dateResponses;
  int scaleValue;
  String freeText;
  int votedAt;
  final bool anonymous;

  /// §18.4.4 rule 1: the counter of an anonymous vote per key image; 0 for a
  /// non-anonymous vote and for one of a sender of 4.2.10 or older.
  final int voteSeq;

  PollVoteRecord({
    required this.pollId,
    required this.voterIdHex,
    this.voterName = '',
    List<int>? selectedOptions,
    Map<int, DateAvailability>? dateResponses,
    this.scaleValue = 0,
    this.freeText = '',
    required this.votedAt,
    this.anonymous = false,
    this.voteSeq = 0,
  })  : selectedOptions = selectedOptions ?? [],
        dateResponses = dateResponses ?? {};

  Map<String, dynamic> toJson() => {
        'pollId': pollId,
        'voterIdHex': voterIdHex,
        'voterName': voterName,
        if (selectedOptions.isNotEmpty) 'selectedOptions': selectedOptions,
        if (dateResponses.isNotEmpty)
          'dateResponses':
              dateResponses.map((k, v) => MapEntry(k.toString(), v.index)),
        'scaleValue': scaleValue,
        if (freeText.isNotEmpty) 'freeText': freeText,
        'votedAt': votedAt,
        'anonymous': anonymous,
        if (voteSeq != 0) 'voteSeq': voteSeq,
      };

  static PollVoteRecord fromJson(Map<String, dynamic> json) => PollVoteRecord(
        pollId: json['pollId'] as String,
        voterIdHex: json['voterIdHex'] as String,
        voterName: json['voterName'] as String? ?? '',
        selectedOptions: (json['selectedOptions'] as List?)?.cast<int>(),
        dateResponses: (json['dateResponses'] as Map?)?.map(
            (k, v) => MapEntry(int.parse(k as String),
                DateAvailability.values[v as int])),
        scaleValue: json['scaleValue'] as int? ?? 0,
        freeText: json['freeText'] as String? ?? '',
        votedAt: json['votedAt'] as int,
        anonymous: json['anonymous'] as bool? ?? false,
        voteSeq: json['voteSeq'] as int? ?? 0,
      );
}

/// A poll (§24.2.1 + aggregated votes).
class Poll {
  final String pollId;         // UUID hex
  final String identityId;     // Owning identity
  String question;
  String description;
  PollType pollType;
  List<PollOption> options;
  PollSettings settings;
  final String groupId;        // Group or channel this poll belongs to
  final String createdByHex;   // Creator's node ID hex
  String createdByName;
  final int createdAt;
  int updatedAt;
  bool closed;

  /// Votes keyed by voterIdHex (non-anonymous) or by key-image hex (anonymous).
  Map<String, PollVoteRecord> votes;

  /// For channel mode: cached snapshot from the creator.
  PollSnapshotCache? cachedSnapshot;

  /// §18.4.2 option B (S457): the vote box of an anonymous group poll — its
  /// secret `s_v` (hex), its holders (card address codec, hex) and its
  /// generation (a member that left draws a new one, V-2 b). `null`: the
  /// poll runs as option A.
  String? voteBoxSeedHex;
  List<String> voteBoxHolders;
  int voteBoxGeneration;

  /// When the own entry was last placed in the box (ms, 0: never) — renewed
  /// at an edge after five days.
  int voteBoxLastLaid;

  /// The own entry was left directly: no relay answered (V-1 b) — a holder
  /// could see this device's address. The card says so.
  bool voteBoxDirect;

  /// §18.4.4: the own counter, and per key image the counter of its latest
  /// withdrawal (a vote with a lower or equal counter stays discarded).
  int ownVoteSeq;
  Map<String, int> revokedSeq;

  Poll({
    required this.pollId,
    required this.identityId,
    required this.question,
    this.description = '',
    required this.pollType,
    required this.options,
    required this.settings,
    required this.groupId,
    required this.createdByHex,
    this.createdByName = '',
    required this.createdAt,
    int? updatedAt,
    this.closed = false,
    Map<String, PollVoteRecord>? votes,
    this.cachedSnapshot,
    this.voteBoxSeedHex,
    List<String>? voteBoxHolders,
    this.voteBoxGeneration = 0,
    this.voteBoxLastLaid = 0,
    this.voteBoxDirect = false,
    this.ownVoteSeq = 0,
    Map<String, int>? revokedSeq,
  })  : updatedAt = updatedAt ?? createdAt,
        votes = votes ?? {},
        voteBoxHolders = voteBoxHolders ?? [],
        revokedSeq = revokedSeq ?? {};

  Map<String, dynamic> toJson() => {
        'pollId': pollId,
        'identityId': identityId,
        'question': question,
        if (description.isNotEmpty) 'description': description,
        'pollType': pollType.index,
        'options': options.map((o) => o.toJson()).toList(),
        'settings': settings.toJson(),
        'groupId': groupId,
        'createdByHex': createdByHex,
        'createdByName': createdByName,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
        'closed': closed,
        if (votes.isNotEmpty)
          'votes': votes.map((k, v) => MapEntry(k, v.toJson())),
        if (cachedSnapshot != null) 'cachedSnapshot': cachedSnapshot!.toJson(),
        if (voteBoxSeedHex != null) 'voteBoxSeed': voteBoxSeedHex,
        if (voteBoxHolders.isNotEmpty) 'voteBoxHolders': voteBoxHolders,
        if (voteBoxGeneration != 0) 'voteBoxGeneration': voteBoxGeneration,
        if (voteBoxLastLaid != 0) 'voteBoxLastLaid': voteBoxLastLaid,
        if (voteBoxDirect) 'voteBoxDirect': true,
        if (ownVoteSeq != 0) 'ownVoteSeq': ownVoteSeq,
        if (revokedSeq.isNotEmpty) 'revokedSeq': revokedSeq,
      };

  static Poll fromJson(Map<String, dynamic> json) => Poll(
        pollId: json['pollId'] as String,
        identityId: json['identityId'] as String? ?? '',
        question: json['question'] as String? ?? '',
        description: json['description'] as String? ?? '',
        pollType: PollType.values[json['pollType'] as int? ?? 0],
        options: (json['options'] as List? ?? [])
            .map((e) => PollOption.fromJson(e as Map<String, dynamic>))
            .toList(),
        settings: PollSettings.fromJson(
            (json['settings'] as Map?)?.cast<String, dynamic>() ?? const {}),
        groupId: json['groupId'] as String? ?? '',
        createdByHex: json['createdByHex'] as String? ?? '',
        createdByName: json['createdByName'] as String? ?? '',
        createdAt: json['createdAt'] as int? ?? 0,
        updatedAt: json['updatedAt'] as int?,
        closed: json['closed'] as bool? ?? false,
        votes: (json['votes'] as Map?)?.map((k, v) => MapEntry(
            k as String,
            PollVoteRecord.fromJson((v as Map).cast<String, dynamic>()))),
        cachedSnapshot: json['cachedSnapshot'] == null
            ? null
            : PollSnapshotCache.fromJson(
                (json['cachedSnapshot'] as Map).cast<String, dynamic>()),
        voteBoxSeedHex: json['voteBoxSeed'] as String?,
        voteBoxHolders: (json['voteBoxHolders'] as List?)?.cast<String>(),
        voteBoxGeneration: json['voteBoxGeneration'] as int? ?? 0,
        voteBoxLastLaid: json['voteBoxLastLaid'] as int? ?? 0,
        voteBoxDirect: json['voteBoxDirect'] as bool? ?? false,
        ownVoteSeq: json['ownVoteSeq'] as int? ?? 0,
        revokedSeq: (json['revokedSeq'] as Map?)
            ?.map((k, v) => MapEntry(k as String, v as int)),
      );
}

/// A PollSnapshot as received by a channel subscriber (§24.3.2).
class PollSnapshotCache {
  final String pollId;
  final int totalVotes;
  final Map<int, int> optionCounts;            // SINGLE/MULTIPLE
  final Map<int, Map<DateAvailability, int>> dateCounts; // DATE
  final double scaleAverage;
  final int scaleCount;
  final bool closed;
  final int snapshotAt;

  PollSnapshotCache({
    required this.pollId,
    required this.totalVotes,
    Map<int, int>? optionCounts,
    Map<int, Map<DateAvailability, int>>? dateCounts,
    this.scaleAverage = 0.0,
    this.scaleCount = 0,
    this.closed = false,
    required this.snapshotAt,
  })  : optionCounts = optionCounts ?? {},
        dateCounts = dateCounts ?? {};

  Map<String, dynamic> toJson() => {
        'pollId': pollId,
        'totalVotes': totalVotes,
        if (optionCounts.isNotEmpty)
          'optionCounts':
              optionCounts.map((k, v) => MapEntry(k.toString(), v)),
        if (dateCounts.isNotEmpty)
          'dateCounts': dateCounts.map((k, v) => MapEntry(
              k.toString(),
              v.map((k2, v2) => MapEntry(k2.index.toString(), v2)))),
        'scaleAverage': scaleAverage,
        'scaleCount': scaleCount,
        'closed': closed,
        'snapshotAt': snapshotAt,
      };

  static PollSnapshotCache fromJson(Map<String, dynamic> json) =>
      PollSnapshotCache(
        pollId: json['pollId'] as String,
        totalVotes: json['totalVotes'] as int? ?? 0,
        optionCounts: (json['optionCounts'] as Map?)?.map(
            (k, v) => MapEntry(int.parse(k as String), v as int)),
        dateCounts: (json['dateCounts'] as Map?)?.map((k, v) => MapEntry(
            int.parse(k as String),
            (v as Map).map((k2, v2) => MapEntry(
                DateAvailability.values[int.parse(k2 as String)],
                v2 as int)))),
        scaleAverage: (json['scaleAverage'] as num?)?.toDouble() ?? 0.0,
        scaleCount: json['scaleCount'] as int? ?? 0,
        closed: json['closed'] as bool? ?? false,
        snapshotAt: json['snapshotAt'] as int? ?? 0,
      );
}

/// Aggregated tally computed locally from [Poll.votes] (groups) or the cached
/// snapshot (channels).
class PollTally {
  final int totalVotes;
  final Map<int, int> optionCounts; // SINGLE/MULTIPLE
  final Map<int, Map<DateAvailability, int>> dateCounts;
  final double scaleAverage;
  final int scaleCount;
  final List<String> freeTextResponses; // Only for FREE_TEXT

  PollTally({
    required this.totalVotes,
    Map<int, int>? optionCounts,
    Map<int, Map<DateAvailability, int>>? dateCounts,
    this.scaleAverage = 0.0,
    this.scaleCount = 0,
    List<String>? freeTextResponses,
  })  : optionCounts = optionCounts ?? {},
        dateCounts = dateCounts ?? {},
        freeTextResponses = freeTextResponses ?? [];

  Map<String, dynamic> toJson() => {
        'totalVotes': totalVotes,
        if (optionCounts.isNotEmpty)
          'optionCounts':
              optionCounts.map((k, v) => MapEntry(k.toString(), v)),
        if (dateCounts.isNotEmpty)
          'dateCounts': dateCounts.map((k, v) => MapEntry(
              k.toString(),
              v.map((k2, v2) => MapEntry(k2.index.toString(), v2)))),
        'scaleAverage': scaleAverage,
        'scaleCount': scaleCount,
        if (freeTextResponses.isNotEmpty) 'freeTextResponses': freeTextResponses,
      };
}
