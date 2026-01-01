/// The objects of the moderation channel as the durable-object class carries
/// them (v4_2 §16.0, §16.3–§16.6, §21.3.1; S442 B1, owner E-9 "B1=a").
///
/// ── ONE CHANNEL, THE KIND IN A BYTE ───────────────────────────────────────
///
/// Every moderation object lives in ONE channel, [kChannelModeration]
/// (mycelium `durable_id.dart`). What kind it is, and which part of the
/// budget it draws on, travels twice:
///
///   * in the identifier (§16.0, 20 B): the kind byte, kind in the high
///     nibble and size class in the low one — the layout of the system
///     channels (`SystemObject.kindSize`), so a holder can tell before
///     fetching whether it would keep the object (a phone holds only part,
///     owner E-6 N-5 a);
///   * in the object itself, because a deposit (`0x90`) and a fetched
///     object carry no identifier: the FRAME below.
///
/// ── THE FRAME ─────────────────────────────────────────────────────────────
///
/// ```
/// frame (1) = 1 | kind (1) | body
/// ```
///
/// The body is the kind's own signed object (registration, vote, …) — the
/// building blocks B2–B9 define it and check it; this file knows only its
/// length. The object hash, and with it the identifier, is over the whole
/// frame, so the kind byte cannot be changed without changing the object.
/// A body checked as one kind is refused when it arrives framed as another
/// (the kind's check sees a body it cannot parse).
library;

import 'dart:typed_data';

import 'package:cleona/core/channels/system_object.dart' show sizeClassOf;
import 'package:mycelium/durable_id.dart';

export 'package:mycelium/durable_id.dart' show kChannelModeration;

/// The format byte of the frame.
const int kModerationFrame = 1;

/// The kinds of the moderation channel (high nibble of the kind byte).
/// 0, 14 and 15 are no kind: an object naming one is malformed.
abstract final class ModerationKind {
  /// Role registration of a pseudonym (§16.5, §16.3 "Publisher
  /// registration"; building block B2).
  static const int registration = 1;

  /// Channel directory entry (§16.3; B3).
  static const int directoryEntry = 2;

  /// Channel report and individual-post report (§16.4 "Reports"; B4).
  static const int report = 3;

  /// CSAM consumption object — the 7-day report lock (§16.4 table, §16.6;
  /// B4/B9).
  static const int consumption = 4;

  /// The case (§16.4 "The case"; B5).
  static const int caseFile = 5;

  /// A juror's vote (§16.4 "Vote via Linkable Ring Signature"; B7).
  static const int vote = 6;

  /// The verdict with its proof (§16.4 "Verdict"; B8).
  static const int verdict = 7;

  /// The closure object of a case without result (§16.4 "Procedure
  /// duration"; B8).
  static const int closure = 8;

  /// The tombstone of a channel (§16.4 "Limit of enforcement"; B8).
  static const int tombstone = 9;

  /// The case head (owner S442 E-18 O-19 a): channel, category, language,
  /// day, round, `jurySize` and the case hash — small, held by the phones of
  /// its language, while the full case is fetched only when drawn. Only the
  /// kind is laid out here (number, part of the budget, holding rule); its
  /// format is built with the case (B5).
  static const int caseHead = 10;

  /// The objects of the CSAM special procedure (§16.6; B9): temp-hide
  /// object, appeal, quorum proof and the case of the content-blind
  /// plausibility jury, told apart by a type byte (`csam_objects.dart`).
  static const int csam = 11;

  /// The channel operator's objection against a first tombstone verdict (§16.4 "Consequence classes"; owner S444 E-14 F-35 a).
  static const int objection = 12;

  /// The resolution object that settles an individual-post report (§16.4
  /// "Reports", §16.0 kind list; `resolution.dart`): signed with the channel
  /// key or under the publisher registration of an admin the directory
  /// entry names; rolling part of the budget (§21.3.1).
  static const int resolution = 13;

  static const List<int> all = [
    registration,
    directoryEntry,
    report,
    consumption,
    caseFile,
    vote,
    verdict,
    closure,
    tombstone,
    caseHead,
    csam,
    objection,
    resolution,
  ];

  static bool known(int kind) => kind >= registration && kind <= resolution;

  /// Kinds that belong to languages (owner S442 E-15 O-11 a, E-18 O-19 a):
  /// their check names the languages ([ModerationCheckResult.languages] in
  /// `moderation_store.dart`) — a registration its own, a directory entry,
  /// case head, verdict, closure or tombstone the channel's — and a phone
  /// holds them only for its languages.
  static bool languageBound(int kind) => switch (kind) {
        registration ||
        directoryEntry ||
        caseHead ||
        verdict ||
        closure ||
        tombstone ||
        csam =>
          true,
        _ => false,
      };

  static String name(int kind) => switch (kind) {
        registration => 'registration',
        directoryEntry => 'directory entry',
        report => 'report',
        consumption => 'consumption object',
        caseFile => 'case',
        vote => 'vote',
        verdict => 'verdict',
        closure => 'closure',
        tombstone => 'tombstone',
        caseHead => 'case head',
        csam => 'CSAM procedure object',
        objection => 'objection',
        resolution => 'resolution object',
        _ => 'kind $kind',
      };
}

/// The three parts of the class budget (§21.3.1 row "Durable-object class
/// per node": "≤ 10 MB, split fixed 6 / 2 / 2 MB (directory+registrations /
/// verdict and deadline-bound types / rolling)"; §25.8).
enum ModerationBudget {
  /// Directory entries and registrations — 6 MB.
  directory(6 * 1024 * 1024),

  /// Verdict and deadline-bound types: cases, case heads, votes, verdicts,
  /// closures, objections, tombstones, consumption objects and the §16.6
  /// objects — 2 MB (§25.8 "cases, votes,
  /// tombstones, badges, CSAM").
  deadline(2 * 1024 * 1024),

  /// Rolling — 2 MB (§21.3.1 "reports and resolution objects"): the reports
  /// and the resolution objects.
  rolling(2 * 1024 * 1024);

  final int bytes;
  const ModerationBudget(this.bytes);

  /// The part [kind] draws on.
  static ModerationBudget of(int kind) => switch (kind) {
        ModerationKind.registration ||
        ModerationKind.directoryEntry =>
          directory,
        ModerationKind.report || ModerationKind.resolution => rolling,
        _ => deadline,
      };
}

/// Whether a held object of [kind] may give way when its part of the budget
/// is full. Nothing in the middle part does — cases, case heads, votes,
/// verdicts, closures, objections, the §16.6 objects, tombstones and
/// consumption objects: "no flooding eviction in the middle part — a full
/// part refuses the newcomer" (§21.3.1 row "Moderation channel"; §16.4
/// "Procedure duration"). The other parts follow the class rule: "on
/// sub-budget overflow, trimming within the sub-budget, newest-first by
/// first-acceptance day" (§21.1 priority 3, §25.8 "Overflow display").
bool moderationTrimmable(int kind) => switch (kind) {
      ModerationKind.caseFile ||
      ModerationKind.caseHead ||
      ModerationKind.vote ||
      ModerationKind.verdict ||
      ModerationKind.closure ||
      ModerationKind.tombstone ||
      // §16.6 objects are deposited like a verdict (§16.5 "Feed-in") and a
      // quorum proof stays as the tombstone does (§16.4 "Procedure
      // duration"): no flooding eviction either.
      ModerationKind.csam ||
      // An objection lives in the middle part, where "no flooding eviction"
      // holds and "a full part refuses the newcomer" (§21.3.1 row "Moderation
      // channel"), and a trimmed objection would turn a disputed first
      // verdict into a tombstone.
      ModerationKind.objection ||
      // The consumption object lies in the middle part too (§21.3.1 row
      // "Moderation channel"); a trimmed one would lift the reporting bond.
      ModerationKind.consumption =>
        false,
      _ => true,
    };

/// One framed moderation object.
class ModerationObject {
  /// The whole frame — what is hashed, held, named and handed out.
  final Uint8List bytes;
  final int kind;

  ModerationObject._(this.bytes, this.kind);

  /// Frames [body] as [kind].
  factory ModerationObject.frame(int kind, Uint8List body) {
    if (!ModerationKind.known(kind)) {
      throw ArgumentError('no moderation kind: $kind');
    }
    return ModerationObject._(
        Uint8List.fromList([kModerationFrame, kind, ...body]), kind);
  }

  /// Reads a frame; `null` when it is none (too short, other format byte,
  /// no kind, no body).
  static ModerationObject? parse(Uint8List bytes) {
    if (bytes.length < 3 || bytes[0] != kModerationFrame) return null;
    if (!ModerationKind.known(bytes[1])) return null;
    return ModerationObject._(Uint8List.fromList(bytes), bytes[1]);
  }

  /// The kind's own object.
  Uint8List get body => Uint8List.sublistView(bytes, 2);

  /// The 16 B hash part of the identifier.
  Uint8List get hash => objectHash(bytes);

  ModerationBudget get budget => ModerationBudget.of(kind);

  /// The kind byte of the identifier (§16.0).
  int get kindSize => moderationKindSize(kind, bytes.length);

  DurableId id({int ageHours = 0}) =>
      DurableId(kChannelModeration, ageHours.clamp(0, 0xFFFF), kindSize, hash);
}

/// The kind byte of a moderation object of [kind] and [length] bytes.
int moderationKindSize(int kind, int length) =>
    (kind << 4) | sizeClassOf(length);

/// The kind named by a kind byte of channel [kChannelModeration].
int moderationKindOf(int kindSize) => kindSize >> 4;
