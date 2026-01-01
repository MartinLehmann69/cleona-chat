/// The registry of the kind bytes — the ONLY place where a
/// number is assigned.
///
/// Every packet begins with a byte that says what it is. Whoever needs a
/// new kind enters it HERE and nowhere else.
///
/// That this file exists has a measured cause: three modules had independently of each other claimed
/// 0x40 and 0x41 for themselves — the outside route, the media lane and the groups. On the same socket
/// that means a packet lands at the wrong recipient. It was found only during wiring; as long as every
/// module was an island, nobody could see it.
///
/// Ranges, so that a new module does not have to guess again:
///
/// | Range | Subject |
/// |---|---|
/// | 0x01-0x0F | first contact |
/// | 0x10-0x1F | messages |
/// | 0x20-0x2F | forwarding |
/// | 0x30-0x3F | post box |
/// | 0x40-0x4F | outside route |
/// | 0x50-0x5F | media |
/// | 0x60-0x6F | groups |
/// | 0x70-0x7F | update (software update) |
/// | 0x80-0x8F | enrolment of an own device (§14.6.1) |
/// | 0x90-0x9F | durable objects (§16.0) |
/// | 0xA0-0xAF | address records at stable neighbours, slice directory (S457) |
/// | 0xB0-0xFF | free |
///
/// The neighbour search (`neighbours.dart`) does NOT belong here: it has its
/// own socket on port 41341 and thus its own number space.
library;

// ── First contact (first_contact.dart) ──────────────────────────────────
const int kBundlePlea = 0x01;
const int kBundle = 0x02;
const int kRequest = 0x03;
const int kAnswer = 0x04;
const int kReceiptFirstContact = 0x05;

// ── Messages (message.dart) ─────────────────────────────────────────
const int kMessage = 0x10;
const int kDeliveryReceipt = 0x11;

// 0x15 (KEM generation notice) gone (S398): the one rotation notice is KEY_ROTATION_BROADCAST.
/// Pair notices (proposal M, S391): ordinary sealed
/// messages to ONE contact, receipted like any, without a history entry.
/// Plaintext = identifier 8 B ‖ payload (`mailbox_pair.dart`). The public day keys of the next 31 days (§8.2 of the
/// proposal): count 1 B, per day u32 ‖ 32 B.
const int kDayKey = 0x16;

// 0x17 ("my new fixed neighbour") is gone: the list rides in every message (`message.dart`).

// ── Amendments to an existing message (amendment.dart) ─────────
// They refer to an existing message by its identifier and are NOT delivery states.
const int kReaction = 0x12;
const int kEdit = 0x13;
const int kReadMark = 0x14;

// ── Passing on (forward.dart) ───────────────────────────────────
const int kForward = 0x20;
const int kUnknownCode = 0x21;

// ── Post box (briefkasten_ablage.dart) ────────────────────────────────
const int kDeposit = 0x30;
const int kDeposited = 0x31;
const int kCollect = 0x32;
const int kHereItIs = 0x33;
const int kNothingThere = 0x34;
/// The holder's task to a collector: 16 B random (S385, F1 = A2).
const int kCollectTask = 0x35;
/// The collector's answer: identifier, random value, bundle, Ed25519 signature.
const int kCollectProof = 0x36;
/// Holder's refusal `0x37 | value 16 | request 8`: not handed out now (invalid, expired or
/// unknown task, or stopped); a holder never stays silent to a request (S399, 30.09.2026).
const int kRefused = 0x37;

// ── Outside route (outside_route.dart) ────────────────────────────────────
const int kWhatIsMyAddress = 0x40;
const int kYourAddressIs = 0x41;
const int kKnock = 0x42;

// ── Board (board.dart, §11.8a, W5) ──────────────────────────
/// Question: kind | random 16 B. 17 B.
const int kAnswerQuestion = 0x43;
/// Answer: kind | random 16 B | address entries. At most 690 B — on
/// the wire exactly one packet like the question, so no amplification.
const int kAnswerAnswer = 0x44;

// ── Keep-alive measurement (mapping_echo.dart, mapping_probe.dart, §8.1) ──
/// Echo request, from the data port: kind | the 16 random bytes of a `0x40`
/// the neighbour answered within the last 180 s. 17 B.
const int kEchoRequest = 0x45;
/// The echo, once, to where that `0x40` came from: kind | the same 16 B.
/// 17 B — not larger than the request, so no amplification.
const int kEcho = 0x46;
/// The neighbour saw a keep-alive under a new address: kind | the 8 B token
/// of that keep-alive. 9 B.
const int kMoved = 0x47;

// ── Open check (open_check.dart, open_check_answer.dart, §8.1) ────────────
/// Is my family open? From the data port to the fixed neighbour: kind |
/// untouched port u16 LE 2 B | random 16 B. 19 B.
const int kIsMyFamilyOpen = 0x48;
/// Try it from here, fixed neighbour to one other open neighbour: kind |
/// type + OBSERVED address 4/16 + port u16 LE (the codec of
/// `card_address.dart`) | the same 16 B. 24 or 36 B.
const int kTryFromHere = 0x49;
/// Open, once, to the observed address and the untouched port: kind | the
/// same 16 B. 17 B.
const int kOpen = 0x4A;

// ── Who are you (who_question.dart, §11.8, D-87) ──────────────────────────
/// Question: kind | random 16 B. 17 B.
const int kWhoAreYou = 0x4B;
/// Answer: kind | the same 16 B | node identifier 16 B. 33 B. A 4.2.3 node
/// drops both kinds without an answer.
const int kIAm = 0x4C;

// ── Media (media.dart, bulk_piece.dart, §9.4) ────────────────────────
const int kMediaAnnouncement = 0x50;
/// Lane 3: one piece sealed under `HKDF(K_T, "bulk/seal")`, the answer to
/// [kBulkCollect] (`bulk_piece.dart`).
const int kMediaPiece = 0x51;
/// Lane 3: leave pieces with a holder — form "open" (proof of work, count)
/// or form "piece".
const int kBulkHold = 0x52;
/// Lane 3: held — the accepted count, later the count really held.
const int kBulkHeld = 0x53;
/// Lane 3: collect everything held under this identifier.
const int kBulkCollect = 0x54;
/// Lane 3: nothing held under this identifier.
const int kBulkNothingHere = 0x55;
/// Lane 2 (§17.6, `stream_frame.dart`): ask a volunteer — size, random.
const int kStreamAsk = 0x56;
/// Lane 2: the volunteer's two cookies, or its refusal.
const int kStreamAnswer = 0x57;
/// Lane 2: join a session with a cookie; echoed once both sides stand.
const int kStreamJoin = 0x58;
/// Lane 2: one sealed piece, forwarded 1:1 by the volunteer.
const int kStreamFrame = 0x59;
/// Lane 2: the recipient's missing list, done, give-up or mark.
const int kStreamMissing = 0x5A;
/// Lane 3 hand-out rate (`bulk_rate.dart`, S457 F-6 stage 2): the holder's head, the collector's mark.
const int kBulkRate = 0x5B;

// ── Groups and channels on the shared key (§16.2.5, `channel_*.dart`) ──
//
// The table of §11.5. Keys travel in ordinary 1:1 deliveries, never as
// packets of their own.

/// Hold: channel value ‖ collect public key ‖ generation public key ‖ author
/// key with its certificate ‖ signature ‖ entry ‖ proof of work on the first
/// deposit under a value at this keeper.
const int kChannelHold = 0x60;
/// Held, or refused (cap, keys, certificate or signature).
const int kChannelHeld = 0x61;
/// Question: channel values ‖ state root ‖ collect public keys ‖ generation
/// public key ‖ signatures.
const int kChannelQuestion = 0x62;
/// Same: the state roots agree.
const int kChannelSame = 0x63;
/// The hashes of the entries a keeper holds under the asked values.
const int kChannelList = 0x64;
/// Fetch: the hashes of the entries the member lacks.
const int kChannelFetch = 0x65;
/// One entry handed out.
const int kChannelEntry = 0x66;
/// End of pass: the number handed out, or nothing here.
const int kChannelEnd = 0x67;
/// Nudge: a post wrapped per pair, steps 1 and 3 only, never acknowledged.
const int kChannelNudge = 0x68;

// ── Update (update_piece.dart) ───────────────────────────────
//
// The fetch path of the public update (V4.2 §26.6.1): a node asks
// a holder for pieces of ONE object — never for individual pieces. S387.

/// Plea: kind | object (SHA-256) 32 B | task 16 B (zeros the first
/// time). 49 B.
const int kPiecePlea = 0x70;

/// The holder's task to a source without a valid task: kind | object
/// 32 B | task 16 B. 49 B — not larger than the plea, so no
/// amplification toward a forged sender address.
const int kPieceTask = 0x71;

/// A piece: kind | fountain block (`fountain_block.dart`) 1041 B.
const int kUpdatePiece = 0x72;

/// The holder does not have this object: kind | object 32 B.
const int kNoPieces = 0x73;

// ── Enrolment of an own device (enrol_window.dart, enrol_wait.dart) ─────
//
// V4.2 §14.6.1 (D-39): the enrolment call on the LAN and the direct
// handover while both devices are present. Every answer is shorter than
// what it answers — no amplification toward a forged sender address.

/// The new device's request, sent directly to the nodes of its segment:
/// kind | value_E 16 B | sealed request.
const int kEnrolCall = 0x80;

/// Heard, by a device whose window is open under that value: kind |
/// value_E 16 B. 17 B. Nobody else answers.
const int kEnrolHeard = 0x81;

/// One handover piece, sent directly: kind | value 16 B | sealed piece.
const int kEnrolPiece = 0x82;

/// The piece arrived: kind | value 16 B | first 16 B of SHA-256(piece).
/// 33 B.
const int kEnrolPieceHeard = 0x83;

// ── Durable objects (durable_*.dart, v4_2 §16.0, §11.5) ─────────────────
//
// The system channels (§16.7) stand on this class. A 4.2.3 node discards
// every kind of this range without an answer (`node_helpers.dart`, D-21).

/// Deposit: kind | channel 1 | the signed object.
const int kDurableDeposit = 0x90;
/// Deposit acknowledged: kind | channel 1 | hash 16. 18 B.
const int kDurableDeposited = 0x91;
/// Fetch: kind | identifier 20 [| blocks already received u16]. 21/23 B.
const int kDurableFetch = 0x92;
/// Object piece: kind | fountain block 1041. 1042 B.
const int kDurablePiece = 0x93;
/// Not held here: kind | identifier 20. 21 B.
const int kDurableNotHeld = 0x94;
/// "Identifiers of channel K since T": kind | channel 1 | T in hours u16
/// (0xFFFF: from the beginning) | own state root 32. 36 B.
const int kDurableStockAsk = 0x95;
/// Answer: kind | channel 1 | "same" 0 or list 1 | identifier blocks in the
/// codec of §5.5 (only in the list form).
const int kDurableStockAnswer = 0x96;
/// "Crash fingerprint known?": kind | channel 1 | random 8 | fingerprint.
const int kDurableFingerprintAsk = 0x97;
/// Answer: kind | channel 1 | the same random 8 | head of the group, or
/// nothing ("unknown").
const int kDurableFingerprintAnswer = 0x98;
/// Deposit attested (channel 3, for `0x91`): kind | channel 1 | attestation 132/164 B
/// (§16.0, `durable_attestation.dart`). Open-part fetch (channel 4, §16.0): kind |
/// identifier 20, 21 B; open part: kind | identifier 20 | open part. 4.2.8 and 4.2.9
/// never get 0x99–0x9B; their dispatch drops them unanswered (`DurableOpenPart`).
const int kDurableAttested = 0x99;
const int kDurableOpenFetch = 0x9A;
const int kDurableOpenPart = 0x9B;
// ── Stable records, slice directory (`stable_record.dart`, S457; 4.2.8–4.2.10 drop them) ──
const int kRecordHold = 0xA0;
const int kRecordHeld = 0xA1;
const int kRecordLookup = 0xA2;
const int kRecordFound = 0xA3;
const int kSliceAsk = 0xA4;
const int kSlice = 0xA5;
/// All assigned numbers — the self-test records that none
/// occurs twice.
const List<int> allKinds = [
  kBundlePlea, kBundle, kRequest, kAnswer, kReceiptFirstContact,
  kMessage, kDeliveryReceipt, kReaction, kEdit, kReadMark,
  kDayKey,
  kForward, kUnknownCode, kDetour, kWhereAreYou, kRegistration, kRegistered,
  kCollectRelay, kRelayedAnswer,
  kDeposit, kDeposited, kCollect, kHereItIs, kNothingThere,
  kCollectTask, kCollectProof, kRefused,
  kWhatIsMyAddress, kYourAddressIs, kKnock,
  kAnswerQuestion, kAnswerAnswer,
  kEchoRequest, kEcho, kMoved,
  kIsMyFamilyOpen, kTryFromHere, kOpen,
  kWhoAreYou, kIAm,
  kMediaAnnouncement, kMediaPiece,
  kBulkHold, kBulkHeld, kBulkCollect, kBulkNothingHere, kBulkRate,
  kStreamAsk, kStreamAnswer, kStreamJoin, kStreamFrame, kStreamMissing,
  kChannelHold, kChannelHeld, kChannelQuestion, kChannelSame, kChannelList,
  kChannelFetch, kChannelEntry, kChannelEnd, kChannelNudge,
  kPiecePlea, kPieceTask, kUpdatePiece, kNoPieces,
  kEnrolCall, kEnrolHeard, kEnrolPiece, kEnrolPieceHeard,
  kDurableDeposit, kDurableDeposited, kDurableFetch, kDurablePiece, kDurableNotHeld,
  kDurableStockAsk, kDurableStockAnswer, kDurableFingerprintAsk, kDurableFingerprintAnswer,
  kDurableAttested, kDurableOpenFetch, kDurableOpenPart,
  kRecordHold, kRecordHeld, kRecordLookup, kRecordFound, kSliceAsk, kSlice,
];

// ── Groups of kinds ────────────────────────────────────────────────
//
// Whoever dispatches a packet asks HERE where it belongs — and not with
// an enumeration of numbers of their own. Otherwise the ranges from
// the table above would stand in the tree a second time, and the table would again
// be only a claim.

bool isFirstContact(int s) => s >= 0x01 && s <= 0x0F;
bool isMessage(int s) =>
    s == kMessage ||
    s == kDeliveryReceipt ||
    isPairNotice(s);
bool isPairNotice(int s) => s == kDayKey;
bool isAmendment(int s) =>
    s == kReaction || s == kEdit || s == kReadMark;
bool isForward(int s) => s >= 0x20 && s <= 0x2F;
/// Subset of [isForward] — the code registration with the fixed neighbour
/// (§8.1); whoever dispatches asks THIS first.
bool isRegistration(int s) => s == kRegistration || s == kRegistered;
/// Subset of [isForward] — collecting through the own fixed neighbour (§8.1).
bool isCollectRelay(int s) => s == kCollectRelay || s == kRelayedAnswer;
bool isPostBox(int s) => s >= 0x30 && s <= 0x3F;
bool isOutsideRoute(int s) => s >= 0x40 && s <= 0x4F;
/// Subset of [isOutsideRoute] — whoever dispatches asks THIS first.
bool isBoard(int s) =>
    s == kAnswerQuestion || s == kAnswerAnswer;
/// Subset of [isOutsideRoute] — the keep-alive measurement (§8.1).
bool isMappingProbe(int s) => s >= kEchoRequest && s <= kMoved;
/// Subset of [isOutsideRoute] — the open check (§8.1).
bool isOpenCheck(int s) => s >= kIsMyFamilyOpen && s <= kOpen;
/// Subset of [isOutsideRoute] — "who are you" (§11.8, D-87).
bool isWho(int s) => s == kWhoAreYou || s == kIAm;
bool isMedia(int s) => s >= 0x50 && s <= 0x5F;
/// Subset of [isMedia] — lane 2, the relayed stream (§17.6).
bool isStream(int s) => s >= kStreamAsk && s <= kStreamMissing;
bool isGroup(int s) => s >= 0x60 && s <= 0x6F;
bool isUpdate(int s) => s >= 0x70 && s <= 0x7F;
bool isEnrolment(int s) => s >= 0x80 && s <= 0x8F;
bool isDurable(int s) => s >= 0x90 && s <= 0x9F;
bool isStableRecord(int s) => s >= kRecordHold && s <= kSlice;

// ── Content bytes of the cover packet (cover_stream_content.dart, S391) ─────────
//
// NOT kinds and not in [allKinds]: the content bytes from §5.5 stand INSIDE the sealed payload
// of a cover packet, behind its feature, and never reach the kind dispatch. A separate number
// space — but a number on the wire, therefore assigned here.
const int kCoverFill = 0x00;
const int kCoverPiece = 0x01;
const int kCoverEntries = 0x02;
// 0x03 (code registration in cover, S391) is gone (F-B, 06.10.2026): registration is `0x24`/`0x25`; not reused.

/// Keep-alive (§8.1): device code 16 B | token 8 B — so that the fixed
/// neighbour can follow a move and report it (`mapping_echo.dart`).
const int kCoverKeepAlive = 0x04;
/// Durable-object identifiers (§5.5, §16.0): count 1 | count × 20 B.
const int kCoverIdentifiers = 0x05;
/// One whole object of the moderation channel (§5.5, §16.5 "Feed-in"): length u16 LE | the framed
/// object without its attestations (`cover_moderation.dart`). Older 4.2 readers treat it as fill.
const int kCoverModeration = 0x06;
/// Door entries (S457 A, `door_entry.dart`): the door list. 4.2.8–4.2.10 treat it as fill.
const int kCoverDoors = 0x07;
/// WebRTC door entries (S461, `webrtc_door_entry.dart`). 4.2.8–4.2.11 treat it as fill.
const int kCoverWebrtcDoors = 0x08;

// ── Forwarding via codes (forward.dart, S391 proposal M, §8.1) ──
//
// Since S391 0x20 and 0x21 carry a code (16 B) instead of the identifier; the
// numbers stay, the format is new (4.2: no legacy format).

/// Pass the inner packet to this address: kind | hop count | next
/// address (type, address, port) | inner `0x20`.
const int kDetour = 0x22;

/// Where are you: kind | hop count (start 2) | code 16 B | ONE part of content.
const int kWhereAreYou = 0x23;

/// Registration with a fixed neighbour (§8.1, F-B): kind | day u32 BE |
/// piece 1 | pieces 1 | count 1 | device code 16 B | count × 16 B codes —
/// the piece of `code_registration.dart` behind the kind. 1048 B for 64 codes.
const int kRegistration = 0x24;

/// Registered, the fixed neighbour's answer to each `0x24`: kind | day u32 BE
/// | piece 1 [| its record key 32 B, S407 a'] [| evidence byte 1, D-113].
/// 6 B (38 B with the key; one more with the evidence byte).
const int kRegistered = 0x25;

/// Collection relay, relayed answer (§8.1; `channel_relay_wire.dart`).
const int kCollectRelay = 0x26;
const int kRelayedAnswer = 0x27;

/// Not a kind — bits in fields of packets above (S407 a'): in the pieces
/// byte of a `0x24`, "this device reads a `0x25` with record key"; in the count
/// byte of a neighbour list (`neighbour_list.dart`), "record keys follow".
/// D-113 (S417): in the pieces byte of a `0x24`, 0x40 "this device reads a `0x25` with evidence byte" (§8.1).
const int kBitReadsKeyedRegistered = 0x80;
const int kBitNeighbourKeysFollow = 0x80;
const int kBitReadsEvidenceRegistered = 0x40;

/// F10 (§9.2 step 2, S440 E-3): in the count byte of a neighbour list, 0x40
/// "a list stamp follows" (4 B, Unix seconds, big endian, behind the last
/// address); in the pieces byte of a `0x24`, 0x20 "this device reads list
/// stamps" — with 32 pieces the low six bits are 0x20 and mean the count,
/// the bit is then not set (`code_registration.dart`).
const int kBitNeighbourStampFollows = 0x40;
const int kBitReadsStampsRegistered = 0x20;
/// List count byte (`neighbour_list.dart`): 0x10 "a renewal part follows" (D-161, §4.3,
/// §9.2), 0x20 "a prekey batch follows" (U-0, §4.6, §9.2).
const int kBitNeighbourPartFollows = 0x10;
const int kBitNeighbourBatchFollows = 0x20;
/// The same byte in an acknowledgement (§9.2, §21.5.5): the display mark, and "the display is withheld".
const int kBitNeighbourDisplayFollows = 0x08;
const int kBitNeighbourDisplayWithheld = 0x04;

/// S444 K1 (§16.3, §16.5): in the first count byte of the channel-3 attestation
/// envelope, 0x80 "an appendix follows the attestations" (`durable_appendix.dart`, `durable_attestation.dart`).
const int kBitAppendixFollows = 0x80;
