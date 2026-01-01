/// What action verdicts do to a channel (v4_2 §16.4 "procedural logic" —
/// "Consequence at 2/3 approval per category", "Consequence classes",
/// "Bad-badge escalation", "Bad-badge probation", "Limit of enforcement",
/// "Numeric parameters", "Every period … counts from the age", "Beta
/// network"; §16.0 kind "tombstone"). Moderation block B8, S443.
///
/// ── PURE FUNCTIONS, NO CLOCK ──────────────────────────────────────────────
///
/// Every function here is evaluated at the minute of the event that asks (a
/// verdict arrives, a directory entry is renewed, the user searches) and
/// derives the state from the objects held and their ages — "deterministically
/// from the age (§16.0) … no timer actor needed" (§16.4 "Bad-badge
/// probation"). Nothing is scheduled, nothing sent (CLAUDE.md rule 5).
/// Ages are minutes since 1970-01-01 00:00 UTC (§16.0 "The attestation"): the
/// live network counts whole UTC days — a live caller passes `day × 1440`, and
/// every live period below is whole days.
///
/// ── THE THREE CONSEQUENCES ────────────────────────────────────────────────
///
///   * NSFW reclassification — reversible class, one procedure;
///   * bad badge with probation, stages 1–3 — reversible class, one
///     procedure each;
///   * channel tombstone — irreversible class: two procedures with disjoint
///     juries and a gap, or the first verdict and an objection period that
///     passed without the channel operator's objection.
///
/// CSAM never runs through here (§16.6).
library;

import 'dart:typed_data';

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/case_file.dart';
import 'package:cleona/core/moderation/directory_entry.dart';
import 'package:cleona/core/moderation/jury_vote.dart' show compareBytes;
import 'package:cleona/core/moderation/moderation_config.dart'
    show JuryConsequence;
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;
import 'package:cleona/core/moderation/verdict.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;

// ── Periods ───────────────────────────────────────────────────────────────

/// The periods of the consequences, per network (v4_2 §16.4 tables).
class ConsequencePeriods {
  /// "temporal gap ≥ 7 days (beta network: 3 minutes)" between the two
  /// procedures of a tombstone — §16.4 "Consequence classes" (Z. 7753), beta
  /// table Z. 7393. Counted from the first action verdict (Z. 7373–7374) to
  /// the start (case age) of the second procedure.
  final int procedureGapMinutes;

  /// "Objection period (irreversible class): 7 days from the first action
  /// verdict" — table Z. 7362, beta 3 minutes Z. 7394.
  final int objectionPeriodMinutes;

  /// "Bad-badge probation: stage 1: 30 days, stage 2: 90 days after
  /// correction" — table Z. 7363, beta 12 / 36 minutes Z. 7398.
  final int probationStage1Minutes;
  final int probationStage2Minutes;

  /// "halving … limited to 90 days" after the tombstone — table Z. 7350,
  /// §16.4 "Limit of enforcement" Z. 7806, beta 36 minutes Z. 7402.
  final int halvingLimitMinutes;

  /// Retention of a closed procedure "30 days after the closure, counted
  /// from the age of the closure object" — §16.4 "Procedure duration"
  /// Z. 7705–7709, beta 12 minutes Z. 7396 (owner S442 E-26 Q-11 a).
  final int closedRetentionMinutes;

  const ConsequencePeriods._(
      this.procedureGapMinutes,
      this.objectionPeriodMinutes,
      this.probationStage1Minutes,
      this.probationStage2Minutes,
      this.halvingLimitMinutes,
      this.closedRetentionMinutes);

  static const ConsequencePeriods live = ConsequencePeriods._(
      7 * 1440, 7 * 1440, 30 * 1440, 90 * 1440, 90 * 1440, 30 * 1440);
  static const ConsequencePeriods beta =
      ConsequencePeriods._(3, 3, 12, 36, 36, 12);

  static ConsequencePeriods forNetwork(NetworkChannel network) =>
      network == NetworkChannel.live ? live : beta;

  static ConsequencePeriods get active => forNetwork(activeNetworkChannel);

  /// Probation of badge [stage] (1 or 2); stage 3 has none.
  int probationOf(int stage) =>
      stage == 1 ? probationStage1Minutes : probationStage2Minutes;
}

// ── An action verdict as the consequences need it ─────────────────────────

/// One valid action verdict with its case — what every consequence below
/// reads. Built by whoever verified the verdict ([Verdict.verify]) and holds
/// its case and the ages (§16.0 "The attestation").
class ActionVerdict {
  final String channelIdHex;
  final JuryConsequence consequence;

  /// SHA-256 of the framed verdict.
  final Uint8List verdictHash;

  /// Age of the verdict.
  final int ageMinute;

  /// Age of its case — the start of its procedure; `null` when this device
  /// never learned it. The verdict then counts in full but not as a second
  /// procedure ([independentProcedures]).
  final int? caseStartMinute;

  /// Record IDs drawn in any round of its case (hex).
  final Set<String> drawnRecordIds;

  /// The evidence-post references of its case (hex).
  final Set<String> evidence;

  ActionVerdict({
    required this.channelIdHex,
    required this.consequence,
    required this.verdictHash,
    required this.ageMinute,
    required this.caseStartMinute,
    required Set<String> drawnRecordIds,
    required Set<String> evidence,
  })  : drawnRecordIds = Set.unmodifiable(drawnRecordIds),
        evidence = Set.unmodifiable(evidence);

  factory ActionVerdict.of(Verdict v, CaseFile c,
      {required int ageMinute, required int caseStartMinute}) {
    if (bytesToHex(v.channelId) != bytesToHex(c.channelId)) {
      throw ArgumentError('verdict and case name different channels');
    }
    return ActionVerdict(
      channelIdHex: bytesToHex(v.channelId),
      consequence: v.consequence,
      verdictHash: v.hash,
      ageMinute: ageMinute,
      caseStartMinute: caseStartMinute,
      drawnRecordIds: {for (final id in c.drawnRecordIds) bytesToHex(id)},
      evidence: {for (final e in c.evidence) bytesToHex(e)},
    );
  }
}

/// The verdicts of [consequence] for [channelIdHex] held at [atMinute],
/// oldest first (then by verdict hash).
List<ActionVerdict> verdictsOf(Iterable<ActionVerdict> all, String channelIdHex,
    JuryConsequence consequence, int atMinute) {
  final out = [
    for (final v in all)
      if (v.channelIdHex == channelIdHex &&
          v.consequence == consequence &&
          v.ageMinute <= atMinute)
        v,
  ]..sort(_byAge);
  return out;
}

int _byAge(ActionVerdict a, ActionVerdict b) {
  final d = a.ageMinute.compareTo(b.ageMinute);
  return d != 0 ? d : compareBytes(a.verdictHash, b.verdictHash);
}

// ── NSFW reclassification ─────────────────────────────────────────────────

/// "Not safe for minors → NSFW reclassification" (§16.4 procedural logic):
/// whether an action verdict reclassifies [channelIdHex] at [atMinute]. The
/// norm names no way back; the reclassification holds while the verdict is
/// held (verdicts stay, §16.4 "Procedure duration").
bool nsfwReclassified(
        Iterable<ActionVerdict> all, String channelIdHex, int atMinute) =>
    verdictsOf(all, channelIdHex, JuryConsequence.reclassifyNsfw, atMinute)
        .isNotEmpty;

// ── Bad badge ─────────────────────────────────────────────────────────────

/// One directory entry of the channel as held: what the probation compares
/// (name, description) and its age (§16.4 "Bad-badge probation").
class EntryVersion {
  final int ageMinute;
  final String name;
  final String description;
  const EntryVersion(this.ageMinute, this.name, this.description);

  /// A version known only by the key of its text ([entryTextKey]): what a
  /// checked verdict keeps of an entry that was replaced since. Compared only
  /// with others of its kind.
  const EntryVersion.keyed(this.ageMinute, String key)
      : name = key,
        description = '';

  bool sameText(EntryVersion o) =>
      name == o.name && description == o.description;
}

class BadgeState {
  /// 0 none, 1 "content questionable", 2 "repeatedly misleading",
  /// 3 permanent (§16.4 "Bad-badge escalation").
  final int stage;

  /// Age of the renewed entry that began probation; `null` while the owner
  /// has not corrected name or description since the last verdict.
  final int? probationStartMinute;

  /// First minute at which the badge drops, `null` without probation.
  final int? probationEndMinute;

  const BadgeState(this.stage, this.probationStartMinute, this.probationEndMinute);

  static const BadgeState none = BadgeState(0, null, null);

  bool get permanent => stage == 3;
}

/// The badge of a channel at [atMinute] from its false-content verdicts
/// [verdicts] and its held directory entries [entries] (§16.4 "Bad-badge
/// escalation", "Bad-badge probation"):
///
///   * a confirmed verdict while there is no badge → stage 1; while the badge
///     stands (with or without probation running) → the next stage; stage 3
///     is permanent;
///   * the reference text of a verdict is the entry held at its age (the
///     newest with age ≤ the verdict's age);
///   * probation begins with the first entry whose name or description
///     differs from that reference, at that entry's age, and runs 30 / 90
///     days (beta 12 / 36 minutes);
///   * when probation runs out without a new verdict, the badge drops to
///     none.
///
/// At an equal minute an entry is taken before a verdict (it is the
/// reference, not a correction).
BadgeState badgeAt({
  required Iterable<ActionVerdict> verdicts,
  required Iterable<EntryVersion> entries,
  required int atMinute,
  ConsequencePeriods? periods,
}) {
  final p = periods ?? ConsequencePeriods.active;
  final events = <({int at, int order, Object item})>[
    for (final e in entries)
      if (e.ageMinute <= atMinute) (at: e.ageMinute, order: 0, item: e),
    for (final v in verdicts)
      if (v.consequence == JuryConsequence.addBadBadge && v.ageMinute <= atMinute)
        (at: v.ageMinute, order: 1, item: v),
  ]..sort((a, b) {
      final d = a.at.compareTo(b.at);
      if (d != 0) return d;
      if (a.order != b.order) return a.order - b.order;
      final x = a.item, y = b.item;
      if (x is ActionVerdict && y is ActionVerdict) {
        return compareBytes(x.verdictHash, y.verdictHash);
      }
      return 0;
    });

  var stage = 0;
  int? start;
  int? end;
  EntryVersion? current;
  EntryVersion? reference;

  void expire(int t) {
    if (stage > 0 && stage < 3 && end != null && t >= end!) {
      stage = 0;
      start = null;
      end = null;
      reference = null;
    }
  }

  for (final ev in events) {
    expire(ev.at);
    final item = ev.item;
    if (item is EntryVersion) {
      current = item;
      if (stage > 0 && stage < 3 && start == null) {
        reference ??= item;
        if (!item.sameText(reference!)) {
          start = item.ageMinute;
          end = item.ageMinute + p.probationOf(stage);
        }
      }
    } else if (stage < 3) {
      stage++;
      start = null;
      end = null;
      reference = current;
    }
  }
  expire(atMinute);
  return stage == 0 ? BadgeState.none : BadgeState(stage, start, end);
}

// ── Tombstone ─────────────────────────────────────────────────────────────

/// Why a channel may be tombstoned (§16.4 "Consequence classes").
class TombstoneBasis {
  final ActionVerdict first;

  /// The second procedure, `null` when the objection period of [first]
  /// passed without objection.
  final ActionVerdict? second;

  /// The minute from which the tombstone holds: the second verdict's age, or
  /// the end of the objection period.
  final int effectiveMinute;

  const TombstoneBasis(this.first, this.second, this.effectiveMinute);

  /// The evidence of both procedures (for the halving, §16.4 "Limit of
  /// enforcement" (2)).
  Set<String> get evidence => {...first.evidence, ...?second?.evidence};
}

/// A valid objection of the channel operator as the consequences read it
/// (kind [ModerationKind.objection], `objection.dart`): the SHA-256 of the
/// framed verdict it names and its age (§16.0). Whoever builds it has
/// checked signature and authority (`checkObjection`); whether it is timely
/// and names the FIRST tombstone verdict is decided here, at the minute of
/// the asking event, because both change with the verdicts held.
typedef HeldObjection = ({Uint8List verdictHash, int ageMinute});

/// Whether [objections] hold one that forces the second procedure against
/// [first] at [atMinute]: it names [first], its age is known by
/// [atMinute], and it falls into [first]'s objection period — only within
/// 7 days (beta 3 minutes) of the first tombstone verdict (owner S444 E-14
/// F-35 a).
bool objectedAgainst(ActionVerdict first, Iterable<HeldObjection> objections,
    int atMinute, ConsequencePeriods periods) {
  final firstHex = bytesToHex(first.verdictHash);
  return objections.any((o) =>
      bytesToHex(o.verdictHash) == firstHex &&
      o.ageMinute <= atMinute &&
      objectionTimely(
          firstVerdictAgeMinute: first.ageMinute,
          objectionAgeMinute: o.ageMinute,
          periods: periods));
}

/// Whether [objectionAgeMinute] falls into the objection period of the first
/// action verdict aged [firstVerdictAgeMinute] ("in which the channel
/// operator forces escalation to the second procedure by mere objection").
bool objectionTimely({
  required int firstVerdictAgeMinute,
  required int objectionAgeMinute,
  ConsequencePeriods? periods,
}) {
  final p = periods ?? ConsequencePeriods.active;
  return objectionAgeMinute >= firstVerdictAgeMinute &&
      objectionAgeMinute <
          firstVerdictAgeMinute + p.objectionPeriodMinutes;
}

/// Whether [second] is an independent second procedure to [first]: another
/// case, a jury disjoint from everyone drawn in the first, and its case
/// starts at least the gap after the first verdict (an unknown start does
/// not count as one).
bool independentProcedures(ActionVerdict first, ActionVerdict second,
    {ConsequencePeriods? periods}) {
  final p = periods ?? ConsequencePeriods.active;
  if (bytesToHex(first.verdictHash) == bytesToHex(second.verdictHash)) {
    return false;
  }
  if (first.channelIdHex != second.channelIdHex) return false;
  final start = second.caseStartMinute;
  if (start == null || start < first.ageMinute + p.procedureGapMinutes) {
    return false;
  }
  return first.drawnRecordIds.intersection(second.drawnRecordIds).isEmpty;
}

/// The tombstone basis of [channelIdHex] at [atMinute], or `null`:
///
///   (a) two irreversible action verdicts whose procedures are independent
///       ([independentProcedures]) — the earliest such pair; or
///   (b) the first irreversible action verdict, its objection period over
///       at [atMinute], and no timely objection naming it among
///       [objections] ([objectedAgainst]).
///
/// A valid objection forces the second, disjoint procedure: it blocks (b)
/// and leaves only (a); without one the first verdict suffices once its
/// period is over (§16.4 "Consequence classes"; owner S444 E-14 F-35 a).
/// (a) goes before (b), so that holders who know of an objection and holders
/// who do not still agree when both hold.
TombstoneBasis? tombstoneBasis({
  required Iterable<ActionVerdict> verdicts,
  required String channelIdHex,
  required Iterable<HeldObjection> objections,
  required int atMinute,
  ConsequencePeriods? periods,
}) {
  final p = periods ?? ConsequencePeriods.active;
  final vs = verdictsOf(
      verdicts, channelIdHex, JuryConsequence.deleteChannel, atMinute);
  if (vs.isEmpty) return null;
  for (var j = 1; j < vs.length; j++) {
    for (var i = 0; i < j; i++) {
      if (independentProcedures(vs[i], vs[j], periods: p)) {
        return TombstoneBasis(vs[i], vs[j], vs[j].ageMinute);
      }
    }
  }
  final first = vs.first;
  final end = first.ageMinute + p.objectionPeriodMinutes;
  if (atMinute < end) return null;
  if (objectedAgainst(first, objections, atMinute, p)) return null;
  return TombstoneBasis(first, null, end);
}

/// The tombstone object (kind 9), format version 1:
///
/// ```
/// version (1) = 1 | channelId (32) | language (2) |
/// path (1: 0 objection period passed, 1 second procedure, 2 CSAM) |
/// path 0/1: first verdict hash (32) | [second verdict hash (32), path 1]
/// path 2:   quorum proof hash (32)  — SHA-256 of the framed
///           `CsamReporterQuorumProof` it is "accompanied by" (§16.6)
/// ```
///
/// A function of its basis, so two placers produce the same bytes. It
/// "takes the place of the directory entry of the same channelId and
/// suppresses every later renewal" (§16.4 "Limit of enforcement" (1)).
/// Path 2 (plan S444 K4, B9 O-2): the stage-3 tombstone of §16.6, placed
/// once the appeal window ended without a successful appeal; whether it
/// holds is the CSAM procedure's question (`csam_procedure.dart`,
/// [CsamStage] `tombstoneDue`), not [holds].
class Tombstone {
  static const int kVersion = 1;

  /// The path byte of the stage-3 tombstone of §16.6.
  static const int kPathCsam = 2;

  final Uint8List bytes;
  final Uint8List channelId;
  final String language;

  /// Path 0/1: the first tombstone verdict; path 2: the quorum proof.
  final Uint8List firstVerdict;
  final Uint8List? secondVerdict;

  /// 0 objection period passed, 1 second procedure, [kPathCsam].
  final int path;

  Tombstone._(this.bytes, this.channelId, this.language, this.firstVerdict,
      this.secondVerdict, this.path);

  /// The stage-3 tombstone of §16.6: the SHA-256 of the framed quorum proof
  /// it is accompanied by, `null` for a tombstone of §16.4.
  Uint8List? get csamProof => path == kPathCsam ? firstVerdict : null;

  /// The stage-3 tombstone of the CSAM procedure for [channelId], naming
  /// the framed quorum proof by its SHA-256 [proofHash] (§16.6: "only after
  /// it elapses without a successful appeal is the tombstone placed,
  /// accompanied by the `CsamReporterQuorumProof`").
  factory Tombstone.csam(
      {required Uint8List channelId,
      required String language,
      required Uint8List proofHash}) {
    if (channelId.length != 32 || proofHash.length != 32) {
      throw ArgumentError('channelId and proof hash are 32 B');
    }
    final t = parse(Uint8List.fromList([
      kVersion,
      ...channelId,
      ...language.codeUnits,
      kPathCsam,
      ...proofHash,
    ]));
    if (t == null) throw ArgumentError('no tombstone: bad language');
    return t;
  }

  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.tombstone, bytes);

  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  String get channelIdHex => bytesToHex(channelId);

  factory Tombstone.of(TombstoneBasis basis, {required String language}) {
    final w = BytesBuilder(copy: false)
      ..addByte(kVersion)
      ..add(_hexBytes(basis.first.channelIdHex))
      ..add(Uint8List.fromList(language.codeUnits))
      ..addByte(basis.second == null ? 0 : 1)
      ..add(basis.first.verdictHash);
    if (basis.second != null) w.add(basis.second!.verdictHash);
    final t = parse(w.toBytes());
    if (t == null) throw ArgumentError('no tombstone: bad channel or language');
    return t;
  }

  static Tombstone? parse(Uint8List body) {
    if (body.length < 68 || body[0] != kVersion) return null;
    final copy = Uint8List.fromList(body);
    final language = String.fromCharCodes(copy, 33, 35);
    if (!RegExp(r'^[a-z]{2}$').hasMatch(language)) return null;
    final path = copy[35];
    if ((path == 0 || path == kPathCsam) && copy.length != 68) return null;
    if (path == 1 && copy.length != 100) return null;
    if (path > kPathCsam) return null;
    return Tombstone._(
        copy,
        Uint8List.sublistView(copy, 1, 33),
        language,
        Uint8List.sublistView(copy, 36, 68),
        path == 1 ? Uint8List.sublistView(copy, 68, 100) : null,
        path);
  }

  /// Whether this tombstone holds at [atMinute] by the verdicts held: the
  /// named verdicts exist for its channel and form a basis — two
  /// independent procedures, or the first irreversible verdict of the
  /// channel with its objection period over and no timely objection. A
  /// tombstone of the CSAM procedure ([csamProof]) never holds by verdicts:
  /// the stage of §16.6 decides it.
  bool holds({
    required Iterable<ActionVerdict> verdicts,
    required Iterable<HeldObjection> objections,
    required int atMinute,
    ConsequencePeriods? periods,
  }) {
    if (path == kPathCsam) return false;
    final p = periods ?? ConsequencePeriods.active;
    final vs = verdictsOf(
        verdicts, channelIdHex, JuryConsequence.deleteChannel, atMinute);
    ActionVerdict? named(Uint8List h) {
      for (final v in vs) {
        if (bytesToHex(v.verdictHash) == bytesToHex(h)) return v;
      }
      return null;
    }

    final first = named(firstVerdict);
    if (first == null) return false;
    if (secondVerdict != null) {
      final second = named(secondVerdict!);
      return second != null &&
          independentProcedures(first, second, periods: p);
    }
    if (!identical(vs.first, first)) return false;
    if (atMinute < first.ageMinute + p.objectionPeriodMinutes) return false;
    return !objectedAgainst(first, objections, atMinute, p);
  }
}

/// The check of kind "tombstone" for the holdings: structure and the
/// channel's language. Whether it holds depends on verdicts and ages, which
/// change with the event minute — evaluated where it is used
/// ([Tombstone.holds]), never as a refusal that would last for good.
ModerationCheck tombstoneCheck() => (Uint8List body) {
      final t = Tombstone.parse(body);
      if (t == null) {
        return const ModerationCheckResult.refused('malformed tombstone');
      }
      return ModerationCheckResult.valid(languages: [t.language]);
    };

// ── Halving ───────────────────────────────────────────────────────────────

/// A tombstone as the halving needs it: its age and the evidence of its
/// procedures.
typedef HeldTombstone = ({int ageMinute, Set<String> evidence});

/// "A new channel starts with a halved report threshold for the same
/// category if it continues the content of a tombstoned channel … only if
/// the same evidence-post hashes reappear; it is limited to 90 days after
/// the tombstone, not cumulative" (§16.4 "Limit of enforcement" (2), table
/// "Threshold modifiers"). True when one of [evidence] equals an evidence
/// reference of a tombstone younger than the limit at [atMinute] — the flag
/// `continuesTombstoned` of `CaseRules.threshold` (B5).
bool continuesTombstoned({
  required Iterable<Uint8List> evidence,
  required Iterable<HeldTombstone> tombstones,
  required int atMinute,
  ConsequencePeriods? periods,
}) {
  final p = periods ?? ConsequencePeriods.active;
  final wanted = {for (final e in evidence) bytesToHex(e)};
  for (final t in tombstones) {
    if (t.ageMinute > atMinute) continue;
    if (atMinute >= t.ageMinute + p.halvingLimitMinutes) continue;
    if (t.evidence.any(wanted.contains)) return true;
  }
  return false;
}

// ── Retention ─────────────────────────────────────────────────────────────

/// Whether the objects of a closed procedure (case, case heads, votes,
/// closure) may be let go at [atMinute]: 30 days (beta 12 minutes) after the
/// age of the object that ended it (§16.4 "Procedure duration"; owner S442
/// E-26 Q-11 a). Verdicts and tombstones stay — never pass them here.
bool closedProcedureReleased({
  required int endAgeMinute,
  required int atMinute,
  ConsequencePeriods? periods,
}) =>
    atMinute >=
    endAgeMinute + (periods ?? ConsequencePeriods.active).closedRetentionMinutes;

// ── The view for the directory (B3) ───────────────────────────────────────

/// The consequences of the held verdicts for the directory view, at the
/// minute of the asking event. [tombstonedAt] and [badgeOfAt] give the
/// function parameters `tombstoned` / `badgeOf` of `DirectoryService`.
class ConsequenceView {
  final List<ActionVerdict> verdicts;

  /// The channel operator's valid objections, per channel (hex).
  final Map<String, List<HeldObjection>> objections;

  /// Held directory entries per channel (hex), for the probation.
  final Map<String, List<EntryVersion>> entries;
  final ConsequencePeriods periods;

  ConsequenceView({
    required Iterable<ActionVerdict> verdicts,
    Map<String, List<HeldObjection>> objections = const {},
    Map<String, List<EntryVersion>> entries = const {},
    ConsequencePeriods? periods,
  })  : verdicts = List.unmodifiable(verdicts),
        objections = Map.unmodifiable(objections),
        entries = Map.unmodifiable(entries),
        periods = periods ?? ConsequencePeriods.active;

  bool nsfw(String channelIdHex, int atMinute) =>
      nsfwReclassified(verdicts, channelIdHex, atMinute);

  BadgeState badge(String channelIdHex, int atMinute) => badgeAt(
        verdicts: [
          for (final v in verdicts)
            if (v.channelIdHex == channelIdHex) v,
        ],
        entries: entries[channelIdHex] ?? const [],
        atMinute: atMinute,
        periods: periods,
      );

  TombstoneBasis? tombstone(String channelIdHex, int atMinute) =>
      tombstoneBasis(
        verdicts: verdicts,
        channelIdHex: channelIdHex,
        objections: objections[channelIdHex] ?? const [],
        atMinute: atMinute,
        periods: periods,
      );

  /// For `DirectoryService(tombstoned: …)`.
  bool Function(String channelIdHex) tombstonedAt(int atMinute) =>
      (ch) => tombstone(ch, atMinute) != null;

  /// For `DirectoryService(badgeOf: …)`: the stage from the verdicts where
  /// a false-content verdict is held (0 once probation ran out), `null`
  /// where none is — then the entry's own field stands.
  int? Function(String channelIdHex) badgeOfAt(int atMinute) => (ch) {
        final any = verdicts.any((v) =>
            v.channelIdHex == ch &&
            v.consequence == JuryConsequence.addBadBadge &&
            v.ageMinute <= atMinute);
        return any ? badge(ch, atMinute).stage : null;
      };

  /// The halving flag for a new case with [evidence], from the tombstones
  /// these verdicts form, each aged at its [TombstoneBasis.effectiveMinute].
  bool continuesTombstonedAt(Iterable<Uint8List> evidence, int atMinute) {
    final channels = {
      for (final v in verdicts)
        if (v.consequence == JuryConsequence.deleteChannel) v.channelIdHex,
    };
    final held = <HeldTombstone>[];
    for (final ch in channels) {
      final b = tombstone(ch, atMinute);
      if (b != null) held.add((ageMinute: b.effectiveMinute, evidence: b.evidence));
    }
    return continuesTombstoned(
        evidence: evidence, tombstones: held, atMinute: atMinute, periods: periods);
  }
}

Uint8List _hexBytes(String hex) {
  final out = Uint8List(hex.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(hex.substring(2 * i, 2 * i + 2), radix: 16);
  }
  return out;
}
