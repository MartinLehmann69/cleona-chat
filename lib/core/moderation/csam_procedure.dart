/// The CSAM special procedure (v4_2 §16.6; moderation block B9, S444):
/// stages by the reporter quorums of the registry, the temp-hide window,
/// the appeal with its suspensive effect, the content-blind plausibility
/// jury, and the condition of the tombstone. The objects are in
/// `csam_objects.dart`.
///
/// ── NO CLOCK ──────────────────────────────────────────────────────────────
///
/// Every period counts from the age (§16.0) of the object that starts it
/// (§16.4 "Every period of this procedure counts from the age … the CSAM
/// temp-hide window from the temp-hide object and the CSAM appeal window
/// from the quorum proof"). Everything here is a pure function of the
/// held objects, their ages and the minute of the asking event — opening
/// the channel, an arriving object, the operator's appeal. No timer, no
/// traffic of its own (CLAUDE.md rule 5). Ages are minutes since 1970 UTC;
/// in the live network whole UTC days × 1440 (as B7/B8 take them).
///
/// ── THE PLAUSIBILITY JURY IS THE JURY OF §16.4 WITH ANOTHER VIEW ──────────
///
/// Its case ([PlausibilityCase]) draws exactly as a case does — selection
/// point H with the CSAM category index, the candidate root of the language
/// and period, `jurySize` from the candidates, no-repeat, inclusion proofs
/// (B5) —, its votes are [JuryVote]s (B7) over a [JuryCaseRef] built from
/// it, and its seats are counted by [evaluateSeats] (B7). What differs is
/// what the jurors see: the directory entry and the reporters' text
/// descriptions, never the reports and never an evidence-post reference.
/// "Approve" is the measure of the appeal proceeding, the verdict
/// "fabricated"; without that quorum the verdict is "plausible" (§16.6
/// "Quorum and procedure").
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/moderation/case_candidates.dart';
import 'package:cleona/core/moderation/case_file.dart'
    show CarriedReport, CaseDraw, CaseRound;
import 'package:cleona/core/moderation/channel_report.dart';
import 'package:cleona/core/moderation/channel_report_ledger.dart'
    show CreditedReport;
import 'package:cleona/core/moderation/csam_objects.dart';
import 'package:cleona/core/moderation/directory_entry.dart'
    show carriedDirectoryEntryRefusal;
import 'package:cleona/core/moderation/jury_selection.dart';
import 'package:cleona/core/moderation/jury_vote.dart'
    show JuryCaseRef, JuryRoundRef;
import 'package:cleona/core/moderation/merkle.dart'
    show compareBytes, merkleVerify;
import 'package:cleona/core/moderation/moderation_config.dart';
import 'package:cleona/core/moderation/moderation_events.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/moderation/seat_ledger.dart';
import 'package:cleona/core/moderation/verdict.dart'
    show VerdictWithCase, VerdictWithCaseResult;
import 'package:cleona/core/util/hex.dart' show bytesToHex, hexToBytes;
import 'package:mycelium/durable_packets.dart' show kDurableObjectAtMost;

/// The periods of §16.6, per network (§16.4 table and "Beta network";
/// owner S442 E-21 N-3 a: temp-hide 6 minutes in the beta network).
class CsamPeriods {
  /// "CSAM Temp-Hide duration: 14 days" — beta 6 minutes.
  final int tempHideMinutes;

  /// "CSAM appeal window (stage 3): 14-day filing deadline" — beta 6
  /// minutes.
  final int appealWindowMinutes;

  /// "Retention of the temp-hide object, from the end of its window: 30
  /// days" — beta 1 hour (§16.4 "Beta network").
  final int tempHideRetentionMinutes;

  const CsamPeriods._(this.tempHideMinutes, this.appealWindowMinutes,
      this.tempHideRetentionMinutes);

  static const CsamPeriods live =
      CsamPeriods._(14 * 1440, 14 * 1440, 30 * 1440);
  static const CsamPeriods beta = CsamPeriods._(6, 6, 60);

  static CsamPeriods forNetwork(NetworkChannel network) =>
      network == NetworkChannel.live ? live : beta;

  static CsamPeriods get active => forNetwork(activeNetworkChannel);
}

/// The minute of an asking event at [now], as the ages are counted: whole
/// UTC days × 1440 in the live network, minutes in the beta network.
int csamEventMinute(DateTime now, {RegistrationAges? ages}) {
  final m = now.toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;
  return (ages ?? RegistrationAges.active).ageInMinutes
      ? m
      : (m ~/ Duration.minutesPerDay) * Duration.minutesPerDay;
}

// ── STAGES 2 AND 3: THE QUORUM OBJECTS ──────────────────────────────────────

/// The result of an assembly: the object, or why there is none yet.
class CsamAssembly {
  final CsamQuorumObject? object;
  final String? pending;
  final int quorum;
  final int tally;

  const CsamAssembly._(this.object, this.pending, this.quorum, this.tally);
}

/// Assembles the temp-hide object ([CsamObjectType.tempHide], stage 2) or
/// the quorum proof ([CsamObjectType.quorumProof], stage 3) of [channelId]
/// from [counted] — the credited CSAM reports of the channel as the report
/// ledger counts them (B4 `ReportLedger.countedFor(channel, illegalCSAM)`:
/// valid, aged, qualified ≥ 30 days and over 18, rate and bond kept, one
/// per pseudonym, oldest first). [registrations]: "Registrierungen_Sprache"
/// of the channel's language in the holder's view (B5
/// `registrationsOfLanguage`). Any node that holds the reports may assemble
/// it (§16.6): it names the `quorum` oldest by their SHA-256 (F-34 a), so
/// two holders with the same attestations produce the same bytes.
CsamAssembly assembleCsamQuorumObject({
  required CsamObjectType type,
  required Uint8List channelId,
  required String language,
  required List<CreditedReport> counted,
  required int registrations,
}) {
  final quorum = type == CsamObjectType.tempHide
      ? CsamQuorums.tempHide(registrations)
      : CsamQuorums.permanent(registrations);
  final ch = bytesToHex(channelId);
  final mine = [
    for (final c in counted)
      if (bytesToHex(c.report.channelId) == ch &&
          c.report.category == ReportCategory.illegalCSAM &&
          c.report.type == ReportType.channel)
        c,
  ];
  if (mine.length < quorum) {
    return CsamAssembly._(null, 'below the quorum', quorum, mine.length);
  }
  final carried = <CarriedReport>[for (final c in mine.take(quorum)) c.held];
  final body = CsamQuorumObject.encode(
      type: type,
      channelId: channelId,
      language: language.toLowerCase(),
      reports: carried);
  if (body.length + 2 > kDurableObjectAtMost) {
    return CsamAssembly._(
        null, 'larger than an object may be', quorum, mine.length);
  }
  return CsamAssembly._(
      CsamQuorumObject.parse(body), null, quorum, mine.length);
}

// ── THE PLAUSIBILITY JURY ───────────────────────────────────────────────────

/// The reporters' text descriptions of [reports] — the reports the appealed
/// object names, as its check read them ([CsamProofCheck.reports]) — what
/// the plausibility jury sees of the reports (§16.6 "Content blindness"):
/// non-empty, unique, sorted by their UTF-8 bytes.
List<String> reporterDescriptionsOf(List<CarriedReport> reports) {
  final byHex = <String, Uint8List>{};
  for (final c in reports) {
    final r = ChannelReport.read(c.object);
    if (r == null || r.description.isEmpty) continue;
    final b = Uint8List.fromList(utf8.encode(r.description));
    byHex[bytesToHex(b)] = b;
  }
  final sorted = byHex.values.toList()..sort(compareBytes);
  return [for (final b in sorted) utf8.decode(b)];
}

/// Assembles the case of the plausibility jury for [appeal] against the
/// object whose reports are [targetReports] (read by its check), `null`
/// with fewer than 5 candidates ("Selection and size:
/// identical to the standard procedure", §16.4 "Below 5 candidates, no
/// jury is formed"). [appealMinute]: the appeal's age — its selection
/// period is `day` (the case takes the period of the latest report that
/// started it, §16.4; the appeal is what starts this one). [excludedHex]:
/// record IDs drawn in an earlier plausibility case of the channel
/// (no-repeat, §16.4 parameter table).
PlausibilityCase? assemblePlausibilityCase({
  required CsamAppeal appeal,
  required int appealMinute,
  required List<CarriedReport> targetReports,
  required Uint8List channelEntry,
  required Iterable<CandidateRegistration> registrations,
  Set<String> excludedHex = const {},
  SelectionPeriods? periods,
  RegistrationAges? ages,
}) {
  final p = periods ?? SelectionPeriods.active;
  final day = p.periodOf(appealMinute);
  final candidates = CandidateSet.of(
      language: appeal.language,
      period: day,
      registrations: registrations,
      periods: p,
      ages: ages);
  final free = candidates.without(excludedHex);
  final jurySize = CaseRules.jurySize(free.length);
  if (jurySize == null) return null;
  final point = selectionPoint(
      channelId: appeal.channelId,
      categoryIndex: ReportCategory.illegalCSAM.index,
      day: day,
      juryRound: 0);
  final body = PlausibilityCase.encode(
    appeal: appeal.hash,
    channelId: appeal.channelId,
    language: appeal.language,
    day: day,
    jurySize: jurySize,
    channelEntry: channelEntry,
    descriptions: reporterDescriptionsOf(targetReports),
    root: candidates.root,
    candidateCount: candidates.size,
    excluded: [for (final h in excludedHex) hexToBytes(h)]..sort(compareBytes),
    rounds: [
      CaseRound(0, Uint8List(0),
          _draw(candidates, nearestRecordIds(point, free, jurySize))),
    ],
  );
  if (body.length + 2 > kDurableObjectAtMost) return null;
  return PlausibilityCase.parse(body);
}

/// The next replacement round of a plausibility case — the rule of §16.4
/// "Replacement rounds" ("only as long as at least 5 seats are open"),
/// as `replacementRound` (B5) applies it to a case. Throws [StateError]
/// below 5 open seats or candidates, and when the round would make the case
/// larger than an object may be.
PlausibilityCase plausibilityReplacementRound(PlausibilityCase c,
    {required int openSeats,
    required CandidateSet candidates,
    required Uint8List basis}) {
  if (openSeats < CaseRules.minOpenSeats) {
    throw StateError('fewer than ${CaseRules.minOpenSeats} seats open');
  }
  if (openSeats > c.jurySize) throw ArgumentError('more seats than jurors');
  if (candidates.language != c.language ||
      candidates.period != c.day ||
      compareBytes(candidates.root, c.root) != 0) {
    throw ArgumentError('not the candidate set of this case');
  }
  final taken = {
    for (final id in c.excluded) bytesToHex(id),
    for (final id in c.drawnRecordIds) bytesToHex(id),
  };
  final round = c.juryRound + 1;
  final next = nearestRecordIds(
      _pointOf(c, round), candidates.without(taken), openSeats);
  if (next.length < CaseRules.minOpenSeats) {
    throw StateError('fewer than ${CaseRules.minOpenSeats} candidates left');
  }
  final grown = c.withRounds(
      [...c.rounds, CaseRound(round, basis, _draw(candidates, next))]);
  if (grown.bytes.length + 2 > kDurableObjectAtMost) {
    throw StateError('larger than an object may be');
  }
  return grown;
}

Uint8List _pointOf(PlausibilityCase c, int round) => selectionPoint(
    channelId: c.channelId,
    categoryIndex: ReportCategory.illegalCSAM.index,
    day: c.day,
    juryRound: round);

List<CaseDraw> _draw(CandidateSet candidates, List<Uint8List> ids) => [
      for (final id in ids)
        () {
          final i = candidates.tree.indexOf(id);
          return CaseDraw(
              candidates[id]!.registration, i, candidates.tree.proof(i));
        }(),
    ];

/// Checks a plausibility case against the appeal it names — what a drawn
/// juror runs before voting. `null`: valid. With [targetReports] (the
/// reports of the appealed object, as its check read them) also that the
/// descriptions are exactly what they state; with [appealMinute] that
/// `day` is the appeal's period.
String? checkPlausibilityCase(PlausibilityCase c,
    {required CsamAppeal appeal,
    List<CarriedReport>? targetReports,
    int? appealMinute,
    SelectionPeriods? periods}) {
  if (compareBytes(c.appeal, appeal.hash) != 0) return 'names another appeal';
  if (!appeal.verify()) return 'appeal not valid';
  final tie = _appealTie(c, appeal);
  if (tie != null) return tie;
  if (!CaseRules.plausibleJurySize(c.jurySize)) return 'jurySize not plausible';
  if (c.rounds.first.drawn.length != c.jurySize) {
    return 'round 0 is not the nominal jury';
  }
  if (appealMinute != null &&
      (periods ?? SelectionPeriods.active).periodOf(appealMinute) != c.day) {
    return 'day is not the appeal\'s period';
  }
  final differ = _descriptionsRefusal(c, targetReports);
  if (differ != null) return differ;
  return plausibilityDrawRefusal(c);
}

/// The reports [appeal] is about, read by the hashes a held quorum object of
/// its stage and report set names; `null` while one of them is not held. The
/// hash binds each report's bytes, so neither an age nor the order nor the
/// reporters' standing enters: every holder that holds them reads the same.
List<CarriedReport>? appealedReports(CsamAppeal appeal,
    Iterable<CsamQuorumObject> quorum, CsamReading reading) {
  final set = bytesToHex(appeal.reportSet);
  for (final q in quorum) {
    if (q.stage != appeal.stage || bytesToHex(q.reportSet) != set) continue;
    final out = <CarriedReport>[];
    for (final h in q.reportHashes) {
      final c = reading.report(h);
      if (c == null || compareBytes(c.hash, h) != 0) return null;
      out.add(c);
    }
    return out;
  }
  return null;
}

/// Why [c] does not belong to [appeal], or `null`: it names another appeal,
/// another channel or language, or shows its jurors other descriptions than
/// the appealed reports state. [targetReports] `null`: not all of them are
/// held here, the descriptions stay unchecked.
String? plausibilityAppealRefusal(PlausibilityCase c,
        {required CsamAppeal appeal, List<CarriedReport>? targetReports}) =>
    _appealTie(c, appeal) ?? _descriptionsRefusal(c, targetReports);

String? _appealTie(PlausibilityCase c, CsamAppeal appeal) {
  if (compareBytes(c.appeal, appeal.hash) != 0) return 'names another appeal';
  if (compareBytes(c.channelId, appeal.channelId) != 0 ||
      c.language != appeal.language) {
    return 'channel or language not the appeal\'s';
  }
  return null;
}

String? _descriptionsRefusal(
    PlausibilityCase c, List<CarriedReport>? targetReports) {
  if (targetReports == null) return null;
  final want = reporterDescriptionsOf(targetReports);
  if (want.length != c.descriptions.length) return 'descriptions differ';
  for (var i = 0; i < want.length; i++) {
    if (want[i] != c.descriptions[i]) return 'descriptions differ';
  }
  return null;
}

/// The part of [checkPlausibilityCase] that needs no appeal: the size of an
/// object, the carried directory entry (signed, of this channel, in the
/// case's language — [carriedDirectoryEntryRefusal]), `jurySize` plausible,
/// round 0 the nominal jury, and every drawn juror a valid registration of
/// the language with both flags, not excluded, drawn once, with its
/// inclusion proof against the root, each round nearest-first to its H.
/// `null`: valid. It reads the case's bytes alone, so every holder decides
/// alike: [csamCheck] runs it at admission, and a phone that checks a
/// plausibility verdict against the case it fetched (§16.4 "A verdict on a
/// phone") where it holds no appeal. Not checked here: whether the root is
/// that of the real registrations, and the tolerance against the own view.
String? plausibilityDrawRefusal(PlausibilityCase c) {
  if (c.bytes.length + 2 > kDurableObjectAtMost) return 'too large';
  final entryRefusal = carriedDirectoryEntryRefusal(c.channelEntry,
      channelId: c.channelId, language: c.language);
  if (entryRefusal != null) return entryRefusal;
  if (!CaseRules.plausibleJurySize(c.jurySize)) return 'jurySize not plausible';
  if (c.rounds.first.drawn.length != c.jurySize) {
    return 'round 0 is not the nominal jury';
  }
  final excluded = {for (final e in c.excluded) bytesToHex(e)};
  final seen = <String>{};
  for (final round in c.rounds) {
    final point = _pointOf(c, round.juryRound);
    Uint8List? last;
    for (final d in round.drawn) {
      final reg = d.registration;
      if (reg.verify() != RegistrationCheck.valid) return 'juror not valid';
      if (!reg.languages.contains(c.language) ||
          !reg.qualifiesAsJurorByFlags) {
        return 'juror not a candidate of the language';
      }
      final id = bytesToHex(d.recordId);
      if (excluded.contains(id)) return 'juror excluded by no-repeat';
      if (!seen.add(id)) return 'juror drawn twice';
      if (!merkleVerify(
          leaf: d.recordId,
          index: d.leafIndex,
          size: c.candidateCount,
          proof: d.proof,
          root: c.root)) {
        return 'inclusion proof fails';
      }
      if (last != null && compareXorDistance(point, last, d.recordId) > 0) {
        return 'draw not nearest-first';
      }
      last = d.recordId;
    }
  }
  return null;
}

/// The [JuryCaseRef] of a plausibility case for its votes (B7) and seats.
/// `caseId` is the hash of the case in round 0 (as B8 `CaseNaming
/// .standard` names a case, owner S444 E-12 F-22 a), `reportId` the
/// appeal's hash, `consequence` [kPlausibilityConsequence].
/// [caseStartMinute]: the case's age; [roundStartMinutes]: the age of each
/// round (round 0 = the case's).
JuryCaseRef plausibilityCaseRef(PlausibilityCase c,
        {required int caseStartMinute, required List<int> roundStartMinutes}) =>
    JuryCaseRef(
      caseId: c.roundZeroHash,
      channelId: c.channelId,
      reportId: c.appeal,
      consequence: kPlausibilityConsequence,
      day: c.day,
      jurySize: c.jurySize,
      caseStartMinute: caseStartMinute,
      rounds: [
        for (var r = 0; r < c.rounds.length; r++)
          JuryRoundRef(
              juryRound: r,
              ring: c.ringOf(r),
              startMinute: r < roundStartMinutes.length
                  ? roundStartMinutes[r]
                  : caseStartMinute),
      ],
    );

/// The two verdicts of §16.6, and the proceeding still running.
enum PlausibilityVerdict {
  running,

  /// The quorum of approvals: the appeal is successful, the hiding lifted.
  fabricated,

  /// Concluded without that quorum (the quorum can no longer be reached, or
  /// the 30-day wall clock expired): the hiding remains.
  plausible,
}

/// The verdict of the seats of a plausibility case (B7 [evaluateSeats]).
/// "Plausible" holds at once when the quorum can no longer be reached
/// (collection S444 30f "F-39 a", as the closure of §16.4 after F-2 b),
/// otherwise only from the case's age + the procedural deadline on — the
/// same moments the verdict object "plausible" counts from
/// ([PlausibilityVerdictObject]), so a desktop with the votes and a phone
/// with the object show the same. A case closed with the state on hand
/// whose quorum could still be reached (fewer than 5 open seats, nobody
/// left to vote) runs until the deadline, as its closure in §16.4 may only
/// be placed then.
PlausibilityVerdict plausibilityVerdictOf(SeatState s) => switch (s.outcome) {
      CaseOutcome.approved => PlausibilityVerdict.fabricated,
      CaseOutcome.deadlineExpired => PlausibilityVerdict.plausible,
      CaseOutcome.exhausted when s.quorumUnreachable =>
        PlausibilityVerdict.plausible,
      _ => PlausibilityVerdict.running,
    };

// ── A PLAUSIBILITY VERDICT WITH A FETCHED CASE (§16.4 "A verdict on a
//    phone", §16.6 "on a phone too"; plan S444 K4) ──────────────────────────

/// The check of a plausibility verdict by a device that checks it against
/// the plausibility case it fetched or holds (§16.6: "Both are deposited,
/// held, checked — on a phone too"), as `checkVerdictWithCase` does for a
/// verdict of §16.4. [verdictBody] is the body of kind
/// [ModerationKind.csam]; [fetchedCase] the framed object at hand for the
/// case it names (`null`: nothing). [appealOf] gives the held appeal the
/// case names; without it the case is checked by its draw alone
/// ([plausibilityDrawRefusal]) — the verdict names the appeal by hash, the
/// case too, and both must agree. [appealedReportsOf] gives the reports of
/// that appeal where all are held ([appealedReports]): a verdict over a case
/// that showed its jurors other descriptions is refused with it, so that it
/// does not count once the case has left.
///
/// A "plausible" without votes carries no proof and names no round: valid
/// structurally, its age decides (`HeldCsamDesk`). Anything at hand that is
/// not the case named is [VerdictWithCase.caseMissing], never a refusal.
VerdictWithCaseResult checkPlausibilityVerdictWithCase({
  required Uint8List verdictBody,
  required Uint8List? fetchedCase,
  CsamAppeal? Function(Uint8List appealHash)? appealOf,
  List<CarriedReport>? Function(CsamAppeal appeal)? appealedReportsOf,
  SelectionPeriods? periods,
}) {
  final v = PlausibilityVerdictObject.parse(verdictBody);
  if (v == null) {
    return const VerdictWithCaseResult.invalid('malformed plausibility verdict');
  }
  if (v.votes.isEmpty) return VerdictWithCaseResult.valid;
  if (fetchedCase == null) {
    return const VerdictWithCaseResult.caseMissing('no case fetched');
  }
  final o = ModerationObject.parse(fetchedCase);
  final c = o == null ||
          o.kind != ModerationKind.csam ||
          csamTypeOf(o.body) != CsamObjectType.plausibilityCase
      ? null
      : PlausibilityCase.parse(o.body);
  if (c == null) {
    return const VerdictWithCaseResult.caseMissing(
        'the fetched object is no plausibility case');
  }
  if (compareBytes(c.roundZeroHash, v.caseId) != 0 ||
      v.highestRound >= c.rounds.length ||
      compareBytes(c.hashOfRound(v.highestRound), v.caseHash) != 0) {
    return const VerdictWithCaseResult.caseMissing(
        'the fetched case is not the one the plausibility verdict names');
  }
  final appeal = appealOf?.call(c.appeal);
  final refusal = appeal == null
      ? plausibilityDrawRefusal(c)
      : checkPlausibilityCase(c,
          appeal: appeal,
          targetReports: appealedReportsOf?.call(appeal),
          periods: periods);
  if (refusal != null) return VerdictWithCaseResult.invalid('case: $refusal');
  // The rings and the core hash do not depend on minutes.
  final ref = plausibilityCaseRef(c,
      caseStartMinute: 0, roundStartMinutes: List.filled(c.rounds.length, 0));
  final why = v.verify(c, ref);
  return why == null
      ? VerdictWithCaseResult.valid
      : VerdictWithCaseResult.invalid('plausibility verdict: $why');
}

/// The `caseLookup` of [csamCheck] over the held objects [held] of kind
/// [ModerationKind.csam]: the held plausibility case of the procedure
/// [caseId] (its round-0 hash) with the most rounds, and its view for the
/// votes — minutes 0, because a check of the votes needs the rings and the
/// core hash, never a minute. `null` while none is held; the check then
/// stays structural, as `verdictCheck` does without the case.
({PlausibilityCase c, JuryCaseRef ref})? Function(Uint8List caseId)
    heldPlausibilityCaseLookup(Iterable<ModerationObject> Function() held) =>
        (Uint8List caseId) {
          PlausibilityCase? best;
          for (final o in held()) {
            if (csamTypeOf(o.body) != CsamObjectType.plausibilityCase) continue;
            final c = PlausibilityCase.parse(o.body);
            if (c == null || compareBytes(c.roundZeroHash, caseId) != 0) {
              continue;
            }
            if (best == null || c.rounds.length > best.rounds.length) best = c;
          }
          if (best == null) return null;
          return (
            c: best,
            ref: plausibilityCaseRef(best,
                caseStartMinute: 0,
                roundStartMinutes: List.filled(best.rounds.length, 0)),
          );
        };

/// The minute each round of [latest] starts (§16.4 "Every period … counts
/// from the age of the object that starts it"): the age of the held
/// plausibility case as it stood after that round — the object of round 0
/// for round 0, the object that added round r for round r. [ageOf] gives
/// the age of a framed object by its SHA-256, `null` while it has none or
/// is not held. `null` when a needed age is missing.
List<int>? plausibilityRoundStarts(
    PlausibilityCase latest, int? Function(Uint8List frameHash) ageOf) {
  final starts = <int>[];
  for (var r = 0; r < latest.rounds.length; r++) {
    final m = ageOf(latest.hashOfRound(r));
    if (m == null) return null;
    starts.add(m);
  }
  return starts;
}

// ── THE PROCEDURE ───────────────────────────────────────────────────────────

/// An object of the procedure with its age (§16.0).
class Aged<T> {
  final T object;
  final int ageMinute;
  const Aged(this.object, this.ageMinute);
}

enum CsamStage {
  /// No temp-hide object, no quorum proof held.
  none,

  /// Stage 2: hidden from search until [CsamState.hiddenUntilMinute].
  tempHidden,

  /// Stage 2 window ended without the stage-3 quorum: shown again.
  unhidden,

  /// Stage 3: extended hiding, the appeal window runs until
  /// [CsamState.appealOpenUntilMinute].
  extendedHidden,

  /// Stage 3 window ended, a timely appeal's proceeding still runs: the
  /// onset of stage 3 is stayed, the hiding stays (§16.6 "Suspensive
  /// effect").
  stayed,

  /// A timely appeal was successful ("fabricated"): the hiding is lifted
  /// and no tombstone follows.
  restored,

  /// Stage 3 window ended without a successful appeal and no proceeding
  /// runs: the tombstone may be placed, accompanied by the quorum proof.
  tombstoneDue,
}

class CsamState {
  final CsamStage stage;
  final int? hiddenUntilMinute;
  final int? appealOpenUntilMinute;

  /// The timely appeals with the verdict of their proceeding.
  final List<({CsamAppeal appeal, PlausibilityVerdict verdict})> appeals;

  /// The temp-hide object and the quorum proof the stages count from.
  final CsamQuorumObject? tempHide;
  final CsamQuorumObject? quorumProof;

  /// SHA-256 of the reports a held temp-hide object or quorum proof names
  /// and this device does not hold (or holds without an age) — that object
  /// does not count until they are fetched (F-34 a). Filled by the desk.
  final List<Uint8List> missingReports;

  /// SHA-256 of the plausibility cases a held "fabricated" verdict names
  /// and this device does not hold — the verdict counts once the case is
  /// fetched and checks (F-33 a). Filled by the desk.
  final List<Uint8List> missingCases;

  /// A quorum proof is held but no temp-hide object of the channel: nothing
  /// is decided (stage [CsamStage.none]) until it is held (§16.0 "Not
  /// held", F-8). The SHA-256 of the framed temp-hide object the proof
  /// implies (`impliedTempHideHash`) — fetch it.
  final Uint8List? missingTempHide;

  /// The held temp-hide objects and quorum proofs (hex of the hash) checked
  /// whole for this answer and found not valid here, so that who asked needs
  /// no second check. Filled by the desk.
  final Set<String> notValid;

  const CsamState(this.stage,
      {this.hiddenUntilMinute,
      this.appealOpenUntilMinute,
      this.appeals = const [],
      this.tempHide,
      this.quorumProof,
      this.missingReports = const [],
      this.missingCases = const [],
      this.missingTempHide,
      this.notValid = const {}});

  CsamState _withMissing(List<Uint8List> reports, List<Uint8List> cases,
          Set<String> notValid) =>
      CsamState(stage,
          hiddenUntilMinute: hiddenUntilMinute,
          appealOpenUntilMinute: appealOpenUntilMinute,
          appeals: appeals,
          tempHide: tempHide,
          quorumProof: quorumProof,
          missingReports: List.unmodifiable(reports),
          missingCases: List.unmodifiable(cases),
          missingTempHide: missingTempHide,
          notValid: Set.unmodifiable(notValid));

  /// Whether search hides the channel.
  bool get hidden => switch (stage) {
        CsamStage.tempHidden ||
        CsamStage.extendedHidden ||
        CsamStage.stayed ||
        CsamStage.tombstoneDue =>
          true,
        _ => false,
      };

  /// Whether the operator may file an appeal now (§16.6 "Right of appeal
  /// and deadline").
  bool get appealable =>
      stage == CsamStage.tempHidden || stage == CsamStage.extendedHidden;

  /// Whether a timely appeal of the stage that runs now is held. Each of
  /// the two windows has its own right of appeal (§16.6 "Right of appeal
  /// and deadline"): a rejected appeal of stage 2 is none of stage 3.
  bool get appealFiled {
    final target = quorumProof ?? tempHide;
    return target != null &&
        appeals.any((a) => a.appeal.stage == target.stage);
  }

  /// What the UI shows (B13) — the answer of `get_channel_moderation_info`.
  Map<String, dynamic> toJson() => {
        'stage': stage.name,
        'hidden': hidden,
        'appealable': appealable,
        if (hiddenUntilMinute != null)
          'hiddenUntilMs': hiddenUntilMinute! * Duration.millisecondsPerMinute,
        if (appealOpenUntilMinute != null)
          'appealOpenUntilMs':
              appealOpenUntilMinute! * Duration.millisecondsPerMinute,
        'appealFiled': appealFiled,
        'appeals': [
          for (final a in appeals)
            {'stage': a.appeal.stage, 'verdict': a.verdict.name},
        ],
      };
}

/// The state of the procedure of [channelId] at [atMinute].
///
/// [tempHides], [proofs], [appeals]: the held objects with their ages;
/// objects of other channels are ignored. The stages count from the
/// EARLIEST valid object of their kind. [authorized]: whether a signer may
/// appeal for the channel (the channel key, owner or admin the directory
/// entry names). [verdictOf]: the verdict of the proceeding a timely
/// appeal convened (from its plausibility case and votes).
CsamState evaluateCsamProcedure({
  required Uint8List channelId,
  required Iterable<Aged<CsamQuorumObject>> tempHides,
  required Iterable<Aged<CsamQuorumObject>> proofs,
  required Iterable<Aged<CsamAppeal>> appeals,
  required bool Function(Uint8List signer) authorized,
  required PlausibilityVerdict Function(Aged<CsamAppeal> appeal) verdictOf,
  required int atMinute,
  CsamPeriods? periods,
}) {
  final p = periods ?? CsamPeriods.active;
  final ch = bytesToHex(channelId);
  Aged<CsamQuorumObject>? earliest(Iterable<Aged<CsamQuorumObject>> xs,
      CsamObjectType type, {int? before}) {
    Aged<CsamQuorumObject>? best;
    for (final x in xs) {
      if (x.object.type != type || bytesToHex(x.object.channelId) != ch) {
        continue;
      }
      if (x.ageMinute > atMinute) continue;
      if (before != null && x.ageMinute >= before) continue;
      if (best == null ||
          x.ageMinute < best.ageMinute ||
          (x.ageMinute == best.ageMinute &&
              compareBytes(x.object.hash, best.object.hash) < 0)) {
        best = x;
      }
    }
    return best;
  }

  final t = earliest(tempHides, CsamObjectType.tempHide);
  // "If the stage-3 quorum is not reached within the deadline, the channel
  // is unhidden again" (§16.6 table, stage 2; S444 normative gap A 23): a
  // quorum proof counts only if its age lies before the end of the
  // temp-hide window — a proof that becomes valid later starts no stage 3.
  // A proof without a held temp-hide object decides nothing: the
  // temp-hide object is "not held" here (§16.0 "Not held"; S444 normative
  // gap 30a, F-8) — it is named missing, and the window is judged once it
  // is held.
  final tempHideEnd = t == null ? null : t.ageMinute + p.tempHideMinutes;
  final q = earliest(proofs, CsamObjectType.quorumProof, before: tempHideEnd);
  if (t == null && q == null) return const CsamState(CsamStage.none);
  if (t == null) {
    return CsamState(CsamStage.none,
        missingTempHide: impliedTempHideHash(q!.object));
  }

  // The timely appeals: valid, by the operator, naming a held object of
  // its stage, filed within that stage's window (from the stage's
  // earliest object): "during the 14-day Temp-Hide window as well as
  // within the 14-day stage-3 appeal window".
  final reportSets = <int, Set<String>>{
    2: {
      for (final x in tempHides)
        if (bytesToHex(x.object.channelId) == ch &&
            x.object.type == CsamObjectType.tempHide)
          bytesToHex(x.object.reportSet),
    },
    3: {
      for (final x in proofs)
        if (bytesToHex(x.object.channelId) == ch &&
            x.object.type == CsamObjectType.quorumProof &&
            (tempHideEnd == null || x.ageMinute < tempHideEnd))
          bytesToHex(x.object.reportSet),
    },
  };
  final timely = <({CsamAppeal appeal, PlausibilityVerdict verdict})>[];
  for (final a in appeals) {
    final ap = a.object;
    if (bytesToHex(ap.channelId) != ch || !ap.verify()) continue;
    if (!authorized(ap.signer)) continue;
    if (!(reportSets[ap.stage]?.contains(bytesToHex(ap.reportSet)) ?? false)) {
      continue;
    }
    final start = ap.stage == 2 ? t.ageMinute : q?.ageMinute;
    final window = ap.stage == 2 ? p.tempHideMinutes : p.appealWindowMinutes;
    if (start == null || a.ageMinute < start || a.ageMinute >= start + window) {
      continue;
    }
    if (a.ageMinute > atMinute) continue;
    timely.add((appeal: ap, verdict: verdictOf(a)));
  }

  final restored =
      timely.any((x) => x.verdict == PlausibilityVerdict.fabricated);
  if (restored) {
    return CsamState(CsamStage.restored,
        appeals: timely, tempHide: t.object, quorumProof: q?.object);
  }
  if (q != null) {
    final until = q.ageMinute + p.appealWindowMinutes;
    if (atMinute < until) {
      return CsamState(CsamStage.extendedHidden,
          appealOpenUntilMinute: until,
          appeals: timely,
          tempHide: t.object,
          quorumProof: q.object);
    }
    final running =
        timely.any((x) => x.verdict == PlausibilityVerdict.running);
    return CsamState(running ? CsamStage.stayed : CsamStage.tombstoneDue,
        appealOpenUntilMinute: until,
        appeals: timely,
        tempHide: t.object,
        quorumProof: q.object);
  }
  final until = t.ageMinute + p.tempHideMinutes;
  return CsamState(
      atMinute < until ? CsamStage.tempHidden : CsamStage.unhidden,
      hiddenUntilMinute: until,
      appealOpenUntilMinute: until,
      appeals: timely,
      tempHide: t.object);
}

// ── §28.8: THE EVENT LINES ──────────────────────────────────────────────────

/// One structured line of the moderation event chain (§28.8 "Logging
/// requirement") for an event of the special procedure, in the common
/// form `MODERATION-EVENT csam-<event> channel=… key=value …`
/// ([moderationEventLine]). The channel appears as its first 16 hex
/// characters, then [fields] in the order given.
String csamEventLine(String event, Uint8List channelId,
        [Map<String, Object> fields = const {}]) =>
    moderationEventLine(csamEventName(event), {
      'channel': bytesToHex(channelId).substring(0, 16),
      ...fields,
    });

/// The line where [q] was found valid here for the first time.
String csamReportsSeenLine(CsamQuorumObject q) =>
    csamEventLine('reports-seen', q.channelId, {
      'object': bytesToHex(q.hash).substring(0, 16),
      'reports': q.reportHashes.length,
    });

// ── THE DESK THE SERVICE ASKS ───────────────────────────────────────────────

enum CsamAppealOutcome {
  filed,
  alreadyFiled,
  notAppealable,
  notOperator,
}

/// What the service (and through it the UI) asks of the procedure.
abstract interface class CsamProcedureDesk {
  /// The state of [channelId] at [atMinute].
  CsamState stateOf(Uint8List channelId, int atMinute);

  /// Files the operator's appeal for [channelId] at [atMinute].
  CsamAppealOutcome fileAppeal(Uint8List channelId, int atMinute);
}

/// The signing key of the operator on this device for a channel.
typedef CsamAppealSigner = ({
  Uint8List publicKey,
  Uint8List Function(Uint8List message) sign,
});

/// A [CsamProcedureDesk] over the objects this device holds. Its inputs
/// are callbacks, so it holds no state of the procedure itself; it
/// remembers only the last stage per channel, to log a change once
/// (§28.8).
class HeldCsamDesk implements CsamProcedureDesk {
  /// The held objects of kind [ModerationKind.csam] with their ages.
  final Iterable<Aged<ModerationObject>> Function() held;

  /// The held votes naming a case (B7).
  final Iterable<HeldVote> Function(Uint8List caseId) votesOf;

  /// The reports a temp-hide object or quorum proof names, with their
  /// attestations, from this device's holdings (F-34 a).
  final CsamReading reading;

  /// Whether [signer] may appeal for [channelId] (from the directory
  /// entry: channel key, owner, admins).
  final bool Function(Uint8List channelId, Uint8List signer) authorized;

  /// The operator's key on this device for [channelId], `null` if this
  /// device holds none.
  final CsamAppealSigner? Function(Uint8List channelId) signerOf;

  /// Where an own appeal goes (the holdings, and from there out as a
  /// verdict is deposited, §16.5 "Feed-in"). Nothing leaves the device
  /// while the moderation channel is not attached (S443 E-2).
  final void Function(ModerationObject object) deposit;

  final void Function(String line) log;

  /// Whether the held plausibility verdict with this hash was checked whole
  /// against its case on this device (`ModerationStore.isChecked`): the case
  /// leaves after its retention, the verdict stays (§16.4 "Procedure
  /// duration").
  final bool Function(Uint8List verdictHash)? isChecked;

  /// Whether the held temp-hide object or quorum proof with this hash was
  /// valid here once, and where that is remembered
  /// (`ModerationStore.quorumSeen`, `markQuorumSeen` — whether it is new).
  final bool Function(Uint8List objectHash)? seen, markSeen;

  /// The language of the held directory entry of a channel (§16.6: "The
  /// language follows from the channel's directory entry"), `null`: none
  /// held.
  final String? Function(Uint8List channelId)? languageOf;
  final CsamPeriods? periods;
  final JuryPeriods? juryPeriods;

  final Map<String, CsamStage> _lastStage = {};
  final Map<String, String> _lastMissing = {};

  HeldCsamDesk({
    required this.held,
    required this.votesOf,
    required this.reading,
    required this.authorized,
    required this.signerOf,
    required this.deposit,
    required this.log,
    this.isChecked,
    this.seen,
    this.markSeen,
    this.languageOf,
    this.periods,
    this.juryPeriods,
  });

  /// Which plausibility cases count for [appeal] — the one answer for the
  /// verdict, the own case and the jurors it blocks
  /// ([plausibilityAppealRefusal]). The reports are read once per appeal,
  /// not once per case.
  bool Function(PlausibilityCase c) countsFor(
      CsamAppeal appeal, Iterable<CsamQuorumObject> quorum) {
    late final reports = appealedReports(appeal, quorum, reading);
    return (c) =>
        _appealTie(c, appeal) == null &&
        plausibilityAppealRefusal(c, appeal: appeal, targetReports: reports) ==
            null;
  }

  /// Whether [v] stands without its case: checked against it here while it
  /// was held, and none of its procedure is among [cases] any more.
  bool settled(PlausibilityVerdictObject v, Iterable<PlausibilityCase> cases) {
    if (!(isChecked?.call(v.hash) ?? false)) return false;
    final id = bytesToHex(v.caseId);
    return !cases.any((c) => bytesToHex(c.roundZeroHash) == id);
  }

  ({
    List<Aged<CsamQuorumObject>> quorum,
    List<Aged<CsamAppeal>> appeals,
    List<Aged<PlausibilityCase>> cases,
    List<Aged<PlausibilityVerdictObject>> verdicts,
  }) _sorted() {
    final quorum = <Aged<CsamQuorumObject>>[];
    final appeals = <Aged<CsamAppeal>>[];
    final cases = <Aged<PlausibilityCase>>[];
    final verdicts = <Aged<PlausibilityVerdictObject>>[];
    for (final h in held()) {
      if (h.object.kind != ModerationKind.csam) continue;
      final body = h.object.body;
      switch (csamTypeOf(body)) {
        case CsamObjectType.tempHide:
        case CsamObjectType.quorumProof:
          final o = CsamQuorumObject.parse(body);
          if (o != null) quorum.add(Aged(o, h.ageMinute));
        case CsamObjectType.appeal:
          final a = CsamAppeal.parse(body);
          if (a != null) appeals.add(Aged(a, h.ageMinute));
        case CsamObjectType.plausibilityCase:
          final c = PlausibilityCase.parse(body);
          if (c != null) cases.add(Aged(c, h.ageMinute));
        case CsamObjectType.plausibilityVerdict:
          final v = PlausibilityVerdictObject.parse(body);
          if (v != null) verdicts.add(Aged(v, h.ageMinute));
        case null:
          break;
      }
    }
    return (
      quorum: quorum,
      appeals: appeals,
      cases: cases,
      verdicts: verdicts
    );
  }

  /// The verdict of the proceeding [appeal] convened. A "fabricated" whose
  /// case has left after it was checked here ([settled]) holds. Otherwise
  /// from the earliest held plausibility case that belongs to the appeal
  /// ([countsFor]):
  /// 1. a held "fabricated" verdict object that checks whole against the
  ///    case — what a phone, which holds no votes, goes by (F-33 a);
  /// 2. a held "plausible" with proof that checks whole against the case —
  ///    the quorum can no longer be reached, it holds at once (collection
  ///    S444 30f "F-39 a"); what a phone without votes goes by;
  /// 3. the votes held on the case (B7 seats), as a desktop counts them:
  ///    "plausible" at once when the quorum can no longer be reached,
  ///    otherwise from the case's age + the procedural deadline on
  ///    ([plausibilityVerdictOf]) — the verdict object "plausible" without
  ///    votes adds nothing a device could not tell from the case's age, so
  ///    it is not needed here.
  /// Without a case a proven "plausible" that is [settled] holds; otherwise
  /// the proceeding runs until the appeal's age + the
  /// procedural deadline and then counts as "plausible" (the inconclusive
  /// expiry of the 30-day wall clock, §16.6 — question in report
  /// S444-BAU-B9); a "fabricated" verdict naming a case this device does
  /// not hold puts that case into [missingCases].
  PlausibilityVerdict _verdict(
      Aged<CsamAppeal> appeal,
      List<Aged<PlausibilityCase>> cases,
      List<Aged<PlausibilityVerdictObject>> verdicts,
      List<Aged<CsamQuorumObject>> quorum,
      int atMinute,
      List<Uint8List> missingCases) {
    final jp = juryPeriods ?? JuryPeriods.active;
    final appealHex = bytesToHex(appeal.object.hash);
    final fabricated = [
      for (final v in verdicts)
        if (v.object.fabricated &&
            bytesToHex(v.object.appeal) == appealHex &&
            v.ageMinute <= atMinute)
          v.object,
    ];
    final provenPlausible = [
      for (final v in verdicts)
        if (v.object.proven &&
            bytesToHex(v.object.appeal) == appealHex &&
            v.ageMinute <= atMinute)
          v.object,
    ];
    final heldCases = [for (final x in cases) x.object];
    if (fabricated.any((v) => settled(v, heldCases))) {
      return PlausibilityVerdict.fabricated;
    }
    final counts =
        countsFor(appeal.object, [for (final q in quorum) q.object]);
    // The earliest held case of the appeal starts the procedure; of that
    // procedure the object with the most rounds is the case as it stands
    // (each replacement round is an object of its own, plan S444 K4), and
    // each round starts at the age of the object that added it.
    Aged<PlausibilityCase>? first;
    for (final x in cases) {
      if (!counts(x.object)) continue;
      if (first == null || x.ageMinute < first.ageMinute) first = x;
    }
    if (first == null) {
      if (provenPlausible.any((v) => settled(v, heldCases))) {
        return PlausibilityVerdict.plausible;
      }
      for (final v in [...fabricated, ...provenPlausible]) {
        missingCases.add(v.caseHash);
      }
      return atMinute >= appeal.ageMinute + jp.procedureDeadlineMinutes
          ? PlausibilityVerdict.plausible
          : PlausibilityVerdict.running;
    }
    final zero = bytesToHex(first.object.roundZeroHash);
    var c = first;
    final ageByHash = <String, int>{};
    for (final x in cases) {
      if (bytesToHex(x.object.roundZeroHash) != zero) continue;
      ageByHash[bytesToHex(x.object.hash)] = x.ageMinute;
      if (x.object.rounds.length > c.object.rounds.length) c = x;
    }
    final starts = plausibilityRoundStarts(
            c.object, (h) => ageByHash[bytesToHex(h)]) ??
        [first.ageMinute];
    final ref = plausibilityCaseRef(c.object,
        caseStartMinute: first.ageMinute, roundStartMinutes: starts);
    for (final v in fabricated) {
      if (v.highestRound >= c.object.rounds.length) {
        missingCases.add(v.caseHash);
        continue;
      }
      if (v.verify(c.object, ref) == null) {
        return PlausibilityVerdict.fabricated;
      }
    }
    for (final v in provenPlausible) {
      if (v.highestRound >= c.object.rounds.length) {
        missingCases.add(v.caseHash);
        continue;
      }
      if (v.verify(c.object, ref) == null) {
        return PlausibilityVerdict.plausible;
      }
    }
    final s = evaluateSeats(
        c: ref,
        votes: votesOf(ref.caseId),
        atMinute: atMinute,
        periods: jp);
    return plausibilityVerdictOf(s);
  }

  @override
  CsamState stateOf(Uint8List channelId, int atMinute) {
    final s = _sorted();
    // F-34 a: a temp-hide object or quorum proof counts only once every
    // report it names is held, valid, aged and in order; one with a report
    // missing waits for it, one that does not hold is ignored. So does one
    // whose reporters are not all qualified by the registrations held here.
    // Once valid here it stays valid. One in another language than the held
    // directory entry's, and an appeal against it, has no effect.
    final ch = bytesToHex(channelId);
    final language = languageOf?.call(channelId);
    bool inLanguage(String l) => language == null || l == language;
    final counting = <Aged<CsamQuorumObject>>[];
    final missingReports = <String, Uint8List>{};
    final unregistered = <String>{}, unqualified = <String>{};
    final notValid = <String>{};
    for (final x in s.quorum) {
      if (bytesToHex(x.object.channelId) != ch) continue;
      if (!inLanguage(x.object.language)) continue;
      if (seen?.call(x.object.hash) ?? false) {
        counting.add(x);
        continue;
      }
      final r = checkCsamQuorumObject(x.object, reading: reading);
      if (!r.valid) notValid.add(bytesToHex(x.object.hash));
      switch (r.status) {
        case CsamProofStatus.valid:
          counting.add(x);
          if (markSeen?.call(x.object.hash) ?? false) {
            log(csamReportsSeenLine(x.object));
          }
        case CsamProofStatus.reportMissing:
          for (final h in r.missing) {
            missingReports[bytesToHex(h)] = h;
          }
        case CsamProofStatus.reportersUnproven:
          unregistered.addAll(r.unregistered.map(bytesToHex));
          unqualified.addAll(r.unqualified.map(bytesToHex));
        case CsamProofStatus.refused:
          break;
      }
    }
    final missingCases = <Uint8List>[];
    final state = evaluateCsamProcedure(
      channelId: channelId,
      tempHides: counting,
      proofs: counting,
      appeals: [
        for (final a in s.appeals)
          if (inLanguage(a.object.language)) a,
      ],
      authorized: (signer) => authorized(channelId, signer),
      verdictOf: (a) =>
          _verdict(a, s.cases, s.verdicts, s.quorum, atMinute, missingCases),
      atMinute: atMinute,
      periods: periods,
    )._withMissing(missingReports.values.toList(), missingCases, notValid);
    final key = ch;
    final tempHideMissing = state.missingTempHide == null ? 0 : 1;
    final missingNow = '${state.missingReports.length}/'
        '${state.missingCases.length}/$tempHideMissing/'
        '${unregistered.length}/${unqualified.length}';
    if ((_lastMissing[key] ?? '0/0/0/0/0') != missingNow) {
      _lastMissing[key] = missingNow;
      log(csamEventLine('missing', channelId, {
        'reports': state.missingReports.length,
        'cases': state.missingCases.length,
        'tempHide': tempHideMissing == 0
            ? '-'
            : bytesToHex(state.missingTempHide!).substring(0, 16),
        'registrations': unregistered.length,
        'unqualified': unqualified.length,
        'minute': atMinute,
      }));
    }
    if (_lastStage[key] != state.stage) {
      _lastStage[key] = state.stage;
      log(csamEventLine('stage', channelId, {
        'stage': state.stage.name,
        'minute': atMinute,
        if (state.tempHide != null)
          'tempHide': bytesToHex(state.tempHide!.hash).substring(0, 16),
        if (state.quorumProof != null)
          'proof': bytesToHex(state.quorumProof!.hash).substring(0, 16),
        'appeals': state.appeals.length,
      }));
    }
    return state;
  }

  @override
  CsamAppealOutcome fileAppeal(Uint8List channelId, int atMinute) {
    final state = stateOf(channelId, atMinute);
    if (!state.appealable) {
      log(csamEventLine('appeal-refused', channelId,
          {'reason': 'not-appealable', 'stage': state.stage.name}));
      return CsamAppealOutcome.notAppealable;
    }
    final target = state.quorumProof ?? state.tempHide!;
    if (state.appeals.any((a) => a.appeal.stage == target.stage)) {
      return CsamAppealOutcome.alreadyFiled;
    }
    final signer = signerOf(channelId);
    if (signer == null || !authorized(channelId, signer.publicKey)) {
      log(csamEventLine('appeal-refused', channelId, {'reason': 'not-operator'}));
      return CsamAppealOutcome.notOperator;
    }
    final appeal = CsamAppeal.against(target,
        signerPk: signer.publicKey, sign: signer.sign);
    deposit(appeal.object);
    log(csamEventLine('appeal-filed', channelId, {
      'stage': target.stage,
      'appeal': bytesToHex(appeal.hash).substring(0, 16),
      'minute': atMinute,
    }));
    return CsamAppealOutcome.filed;
  }
}

/// The hiding a profile still carries from before D-146 (the 3.x flag
/// `ChannelInfo.isCsamHidden`, set by the subscriber-count thresholds
/// removed in S443 B12): whether its temp-hide window has ended at [now].
/// The timer that lifted it fell with B12; the lift is now evaluated at
/// the next event (BUGFIX_CURRENT S443). Stage 3 of that era has its own
/// end ([preD146CsamStage3Expired]).
bool legacyCsamHideExpired(DateTime hiddenSince, DateTime now,
    {CsamPeriods? periods}) {
  final p = periods ?? CsamPeriods.active;
  return !now.isBefore(hiddenSince.add(Duration(minutes: p.tempHideMinutes)));
}

/// Stage 3 a profile still carries from before D-146
/// (`ChannelInfo.csamStage3Active`, set by the subscriber-count thresholds
/// removed in S443 B12): whether its hiding has ended at [now]. It carries
/// no [CsamQuorumObject] proof, and "no tombstone is applied without this
/// proof" (§16.6), so it can never end in a tombstone; it ends where the
/// stage 3 of §16.6 ends at the latest without a valid proof: stage 3
/// takes effect only within the temp-hide window, and its appeal window
/// runs from there — [hiddenSince] + temp-hide + appeal window (28 days
/// live, 12 minutes beta). S444 F-8 (B9 question 8, owner E-18).
bool preD146CsamStage3Expired(DateTime hiddenSince, DateTime now,
    {CsamPeriods? periods}) {
  final p = periods ?? CsamPeriods.active;
  return !now.isBefore(hiddenSince.add(
      Duration(minutes: p.tempHideMinutes + p.appealWindowMinutes)));
}
