/// Assembling a case, drawing a replacement round, and checking a case
/// (v4_2 §16.4 "The case", "Jury selection", "Verifiability of the
/// selection", "Voting and replacement"; owner S442 E-8 N-12 a, E-26 "Q-9
/// b", "Q-10 a"). Moderation block B5, S443. Format: `case_file.dart`.
///
/// ── WHAT THE ASSEMBLY DEPENDS ON ──────────────────────────────────────────
///
/// Only on what the holder holds: the reports with their attestations, the
/// registrations with theirs, the earlier cases of the channel, the spent
/// reports — never on the moment it runs. Two holders that hold the same
/// produce the same bytes (§16.4: "two independent placements of the same
/// case from the same attestations produce bit-identical objects and
/// deduplicate").
///
/// Two building blocks are not built yet and come in as [CaseReading]:
/// the report object (B4: channel, category, reporter pseudonym, evidence
/// posts, signature) and the attestation (B11: the minute an object's age
/// counts from — the earliest of k = 2 attestations under different witness
/// keys, §16.0).
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/case_candidates.dart';
import 'package:cleona/core/moderation/case_file.dart';
import 'package:cleona/core/moderation/directory_entry.dart'
    show carriedDirectoryEntryRefusal;
import 'package:cleona/core/moderation/jury_selection.dart';
import 'package:cleona/core/moderation/merkle.dart';
import 'package:cleona/core/moderation/moderation_config.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex, hexToBytes;
import 'package:mycelium/durable_attestation.dart'
    show DurableAttestation, attestedMinute;
import 'package:mycelium/durable_packets.dart' show kDurableObjectAtMost;

/// What the report block (B4) says about a valid report.
typedef CaseReportFacts = ({
  Uint8List channelId,
  int category,
  Uint8List pseudonym,
  List<Uint8List> evidence,

  /// An individual-post report (its evidence is its one post), not a channel
  /// report — decides the case's lower evidence bound (S444 E-16 F-37 b).
  bool individualPost,
});

/// The fewest evidence posts a case may carry: [CaseFile.evidenceAtLeast] as
/// soon as one carried report is a channel report, otherwise 1 — a case of
/// escalated individual-post reports alone may name the one post they all
/// report (owner S444 E-16 "F-37 b").
int caseEvidenceAtLeast(Iterable<CaseReportFacts> carried) =>
    carried.every((f) => f.individualPost) ? 1 : CaseFile.evidenceAtLeast;

/// The two readings the case needs from blocks not built here.
class CaseReading {
  /// B4: reads and verifies a report object (the moderation frame as held);
  /// `null` if it is no valid report.
  final CaseReportFacts? Function(Uint8List report) report;

  /// B11: the minute the report's age counts from, from [attestations];
  /// `null` if they do not give one (fewer than k = 2 under different
  /// witness keys, or a signature fails).
  final int? Function(Uint8List report, List<Uint8List> attestations)
      ageMinute;

  const CaseReading({required this.report, required this.ageMinute});
}

/// The age reading of B11 (`durable_attestation.dart`) for [CaseReading]:
/// the attestations that parse, verify and attest exactly [report] (its
/// SHA-256), and of them the minute of the earliest of k = 2 under
/// different witness keys ([attestedMinute]); `null` below two keys.
int? attestedReportMinute(Uint8List report, List<Uint8List> attestations) {
  final sha = SodiumFFI().sha256(report);
  final valid = <DurableAttestation>[
    for (final b in attestations)
      if (DurableAttestation.parse(b) case final a?)
        if (a.isFor(sha) && a.verify()) a,
  ];
  return valid.isEmpty ? null : attestedMinute(valid);
}

/// The result of an assembly: a case, or why there is none yet.
class CaseAssembly {
  final CaseFile? caseFile;
  final String? pending;

  /// The threshold that applied (after the modifiers).
  final int threshold;

  /// Valid, deduplicated, unspent reports counted.
  final int tally;

  const CaseAssembly._(this.caseFile, this.pending, this.threshold, this.tally);
}

class _Counted {
  final CarriedReport report;
  final CaseReportFacts facts;
  final int minute;
  _Counted(this.report, this.facts, this.minute);
}

/// Assembles the case of [channelId] and [category] from the holder's view.
///
/// [reports]: every report the holder holds (any channel — the others are
/// skipped). [spentReports]: the SHA-256 (hex) of every report carried in
/// a CLOSED case of this channel and category (Q-10 a: "a report carried in
/// a closed case is spent"). [earlierCases]: the cases of this channel the
/// holder holds (no-repeat); a placement of this same procedure among them
/// is not "earlier" and is skipped. [earlierVerdicts]: the verdicts of this
/// channel in effect, each with the jurors drawn in its case (hex) — the
/// verdict stays when its case has left. [continuesTombstoned]: the halving
/// of §16.4 "Limit of enforcement", decided by the verdict block (B8).
CaseAssembly assembleCase({
  required Uint8List channelId,
  required ReportCategory category,
  required String language,
  required Uint8List channelEntry,
  required Iterable<CarriedReport> reports,
  required CaseReading reading,
  required Iterable<CandidateRegistration> registrations,
  Set<String> spentReports = const {},
  Iterable<CaseFile> earlierCases = const [],
  Iterable<({Uint8List caseId, Set<String> drawn})> earlierVerdicts = const [],
  bool continuesTombstoned = false,
  SelectionPeriods? periods,
  RegistrationAges? ages,
}) {
  if (category == ReportCategory.illegalCSAM) {
    throw ArgumentError('CSAM has no case: special procedure (§16.6)');
  }
  final p = periods ?? SelectionPeriods.active;
  final a = ages ?? RegistrationAges.active;
  final lang = language.toLowerCase();
  final regs = registrations.toList();
  final chHex = bytesToHex(channelId);

  // 1. Valid, unspent reports of this channel and category, one object once.
  final byHash = <String, _Counted>{};
  for (final rep in reports) {
    final facts = reading.report(rep.object);
    if (facts == null) continue;
    if (bytesToHex(facts.channelId) != chHex) continue;
    if (facts.category != category.index) continue;
    final h = bytesToHex(rep.hash);
    if (spentReports.contains(h)) continue;
    final minute = reading.ageMinute(rep.object, rep.attestations);
    if (minute == null) continue;
    final held = byHash[h];
    if (held == null || minute < held.minute) {
      byHash[h] = _Counted(rep, facts, minute);
    }
  }
  // 2. Oldest first: by minute, then by object hash; one per pseudonym.
  final ordered = byHash.values.toList()..sort(_byAge);
  final seen = <String>{};
  final counted = [
    for (final c in ordered)
      if (seen.add(bytesToHex(c.facts.pseudonym))) c,
  ];

  // 3. No-repeat (§16.4): everyone drawn for this channel in an earlier
  //    case — of any category, so the second procedure of a tombstone has
  //    a disjoint jury (§16.4 "Consequence classes").
  final excludedHex = <String>{};
  final earlierIds = <String, Uint8List>{};
  final ownSet = {for (final c in counted) bytesToHex(c.report.hash)};
  for (final e in earlierCases) {
    if (bytesToHex(e.channelId) != chHex) continue;
    // A case whose reports are all still unspent is not closed: it is a
    // placement of this procedure, not an earlier one.
    if (e.category == category.index && ownSet.containsAll(e.reportHashes)) {
      continue;
    }
    earlierIds[bytesToHex(e.roundZeroHash)] = e.roundZeroHash;
    for (final id in e.drawnRecordIds) {
      excludedHex.add(bytesToHex(id));
    }
  }
  for (final v in earlierVerdicts) {
    earlierIds[bytesToHex(v.caseId)] = v.caseId;
    excludedHex.addAll(v.drawn);
  }

  // 4. Threshold, and the doubling below 5 candidates (§16.4).
  final registrationCount = registrationsOfLanguage(lang, regs);
  final base = CaseRules.threshold(registrationCount,
      continuesTombstoned: continuesTombstoned);
  CaseAssembly pending(String why, int t) =>
      CaseAssembly._(null, why, t, counted.length);
  var threshold = base;
  for (var attempt = 0; attempt < 2; attempt++) {
    if (counted.length < threshold) {
      return pending(
          attempt == 0
              ? 'below the threshold'
              : 'fewer than ${CaseRules.juryFloor} candidates; the doubled '
                  'threshold is not reached',
          threshold);
    }
    final carried = counted.sublist(0, threshold);
    final day = p.periodOf(carried.last.minute);
    final candidates = CandidateSet.of(
        language: lang, period: day, registrations: regs, periods: p, ages: a);
    final free = candidates.without(excludedHex);
    final jurySize = CaseRules.jurySize(free.length);
    if (jurySize == null) {
      threshold = CaseRules.threshold(registrationCount,
          fewCandidates: true, continuesTombstoned: continuesTombstoned);
      continue;
    }
    final point = selectionPoint(
        channelId: channelId,
        categoryIndex: category.index,
        day: day,
        juryRound: 0);
    final round0 = CaseRound(0, Uint8List(0),
        _draw(candidates, nearestRecordIds(point, free, jurySize)));
    final evidence = caseEvidence([for (final c in carried) c.facts.evidence]);
    final atLeast = caseEvidenceAtLeast([for (final c in carried) c.facts]);
    if (evidence.length < atLeast) {
      return pending('fewer than $atLeast evidence posts', threshold);
    }
    final body = encodeCase(
      channelId: channelId,
      category: category.index,
      language: lang,
      day: day,
      jurySize: jurySize,
      channelEntry: channelEntry,
      reports: [for (final c in carried) c.report],
      evidence: evidence,
      root: candidates.root,
      candidateCount: candidates.size,
      excluded: [for (final h in excludedHex) hexToBytes(h)]
        ..sort(compareBytes),
      earlier: earlierIds.values.toList()..sort(compareBytes),
      rounds: [round0],
    );
    if (body.length + 2 > kDurableObjectAtMost) {
      return pending('larger than an object may be', threshold);
    }
    return CaseAssembly._(CaseFile.parse(body)!, null, threshold,
        counted.length);
  }
  return pending('fewer than ${CaseRules.juryFloor} candidates', threshold);
}

/// The next replacement round (§16.4 "Voting and replacement"): `juryRound
/// + 1` draws the next XOR candidates for the [openSeats] open seats, "but
/// only as long as at least 5 seats are open" — below that it throws
/// [StateError] and the case is to be closed with the state on hand. It
/// throws [StateError] as well when the round would make the case larger
/// than an object may be: no holder would take it, and its case head would
/// name a case nobody has.
/// [candidates] must be the candidate set of the case's language and day
/// with the root the case carries. [basis]: what the case records about
/// the votes and timeouts that freed the seats (B7 defines it).
CaseFile replacementRound(CaseFile c,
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
      c.selectionPointOf(round), candidates.without(taken), openSeats);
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

List<CaseDraw> _draw(CandidateSet candidates, List<Uint8List> ids) => [
      for (final id in ids)
        () {
          final i = candidates.tree.indexOf(id);
          return CaseDraw(
              candidates[id]!.registration, i, candidates.tree.proof(i));
        }(),
    ];

/// The evidence posts a case carries (§16.4 "the 3–10 evidence posts"; owner
/// S444 E-12 F-25 a): of the posts [named] by the carried reports (one list
/// per report), the [CaseFile.evidenceAtMost] named by the most reports — a
/// report names a post once, however often it lists it —, at an equal count
/// the smaller SHA-256 first; returned sorted ascending as the case stores
/// them. A function of the carried set alone, so two assemblers of the same
/// set carry the same posts. May be shorter than [caseEvidenceAtLeast];
/// such a case is not formed.
List<Uint8List> caseEvidence(Iterable<List<Uint8List>> named) {
  final counts = <String, int>{};
  final posts = <String, Uint8List>{};
  for (final report in named) {
    for (final hex in {for (final e in report) bytesToHex(e)}) {
      counts[hex] = (counts[hex] ?? 0) + 1;
      posts[hex] ??= hexToBytes(hex);
    }
  }
  final ranked = posts.values.toList()
    ..sort((x, y) {
      final d = counts[bytesToHex(y)]!.compareTo(counts[bytesToHex(x)]!);
      return d != 0 ? d : compareBytes(x, y);
    });
  return ranked.take(CaseFile.evidenceAtMost).toList()..sort(compareBytes);
}

int _byAge(_Counted x, _Counted y) {
  final m = x.minute.compareTo(y.minute);
  return m != 0 ? m : compareBytes(x.report.hash, y.report.hash);
}

/// Checks a case body (§16.4) — what a holder runs before it keeps one,
/// and a drawn juror before it votes. `null`: valid; else the refusal.
///
/// Checked: the canonical encoding; category (never CSAM); the carried
/// directory entry: signed, of this channel, in the case's language
/// ([carriedDirectoryEntryRefusal]); the band of
/// the report count; every carried report valid, of this channel and
/// category, one per pseudonym, in the order of their age; `day` = the
/// period of the latest; the evidence = 3..10 posts, exactly the most named
/// of what the reports name ([caseEvidence], S444 E-12 F-25 a); `jurySize`
/// plausible (5..11, "taken from the case object, not recomputed"); every
/// drawn juror a valid registration of the language with both flags, not
/// excluded, drawn once, with an inclusion proof against the root, each
/// round nearest-first to its H. With [ownView] (a holder that holds the
/// registry, the same language and period) also the tolerance check of
/// §16.4. NOT checked here: whether the root is the legitimate one (≥ 2
/// attestations naming it, B11) and whether [CaseFile.excluded] is
/// complete (needs the earlier cases).
String? checkCase(Uint8List body,
    {required CaseReading reading,
    CandidateSet? ownView,
    SelectionPeriods? periods}) {
  final p = periods ?? SelectionPeriods.active;
  final c = CaseFile.parse(body);
  if (c == null) return 'malformed';
  if (body.length + 2 > kDurableObjectAtMost) return 'too large';
  if (c.category >= ReportCategory.values.length ||
      c.category == ReportCategory.illegalCSAM.index) {
    return 'no case category';
  }
  final entryRefusal = carriedDirectoryEntryRefusal(c.channelEntry,
      channelId: c.channelId, language: c.language);
  if (entryRefusal != null) return entryRefusal;
  if (!CaseRules.plausibleJurySize(c.jurySize)) return 'implausible jurySize';
  final n = c.reports.length;
  if (n < CaseRules.carriedReportsAtLeast ||
      n > CaseRules.carriedReportsAtMost) {
    return 'implausible report count';
  }
  if (c.evidence.isEmpty || c.evidence.length > CaseFile.evidenceAtMost) {
    return 'evidence count outside 1..${CaseFile.evidenceAtMost}';
  }
  final pseudonyms = <String>{};
  final named = <List<Uint8List>>[];
  final facts = <CaseReportFacts>[];
  int? lastMinute;
  Uint8List? lastHash;
  for (final rep in c.reports) {
    final f = reading.report(rep.object);
    if (f == null) return 'invalid report';
    if (bytesToHex(f.channelId) != bytesToHex(c.channelId) ||
        f.category != c.category) {
      return 'report of another channel or category';
    }
    if (!pseudonyms.add(bytesToHex(f.pseudonym))) return 'pseudonym twice';
    final m = reading.ageMinute(rep.object, rep.attestations);
    if (m == null) return 'report without age';
    if (lastMinute != null &&
        (m < lastMinute ||
            (m == lastMinute && compareBytes(rep.hash, lastHash!) <= 0))) {
      return 'reports out of order';
    }
    lastMinute = m;
    lastHash = rep.hash;
    named.add(f.evidence);
    facts.add(f);
  }
  if (p.periodOf(lastMinute!) != c.day) return 'day is not the latest report';
  final atLeast = caseEvidenceAtLeast(facts);
  if (c.evidence.length < atLeast) {
    return 'evidence count outside $atLeast..${CaseFile.evidenceAtMost}';
  }
  final evidence = caseEvidence(named);
  if (evidence.map(bytesToHex).join() != c.evidence.map(bytesToHex).join()) {
    return 'evidence differs from the reports';
  }
  final excluded = {for (final id in c.excluded) bytesToHex(id)};
  final drawnBefore = <String>{};
  for (final round in c.rounds) {
    if (round.juryRound == 0 && round.drawn.length != c.jurySize) {
      return 'round 0 is not the jury size';
    }
    if (round.juryRound == 0 && round.basis.isNotEmpty) return 'round 0 basis';
    if (round.juryRound > 0 &&
        (round.drawn.length < CaseRules.minOpenSeats ||
            round.drawn.length > c.jurySize)) {
      return 'replacement round outside 5..jurySize';
    }
    final point = c.selectionPointOf(round.juryRound);
    Uint8List? previous;
    for (final d in round.drawn) {
      final r = d.registration;
      if (r.verify() != RegistrationCheck.valid) return 'invalid juror';
      if (!r.languages.contains(c.language) || !r.qualifiesAsJurorByFlags) {
        return 'juror not a candidate';
      }
      final hex = bytesToHex(d.recordId);
      if (excluded.contains(hex)) return 'excluded juror drawn';
      if (drawnBefore.contains(hex)) return 'juror drawn twice';
      if (!merkleVerify(
          leaf: d.recordId,
          index: d.leafIndex,
          size: c.candidateCount,
          proof: d.proof,
          root: c.root)) {
        return 'inclusion proof fails';
      }
      if (previous != null &&
          compareXorDistance(point, previous, d.recordId) >= 0) {
        return 'drawn not nearest-first';
      }
      previous = d.recordId;
    }
    if (ownView != null &&
        ownView.language == c.language &&
        ownView.period == c.day) {
      final pool = ownView.without({...excluded, ...drawnBefore});
      for (final d in round.drawn) {
        if (!withinTolerance(
            recordId: d.recordId,
            point: point,
            ownCandidates: pool,
            jurySize: c.jurySize)) {
          return 'juror outside the tolerance';
        }
      }
    }
    for (final d in round.drawn) {
      drawnBefore.add(bytesToHex(d.recordId));
    }
  }
  return null;
}

/// The hook `ModerationStore.caseRoots` (B11) asks for a case: the root the
/// case carries and this holder's own root of the case's language and
/// selection period ([ownView], the holder's candidate set) — what its
/// attestation of the case names (§16.0 "The attestation", §16.4 "a case
/// counts as verifiable once ≥ 2 attestations under different witness keys
/// name the root it carries"). `null` for anything that is no case.
({Uint8List carried, Uint8List own})? Function(ModerationObject o)
    caseRootsOf(CandidateSet Function(String language, int day) ownView) =>
        (ModerationObject o) {
          if (o.kind != ModerationKind.caseFile) return null;
          final c = CaseFile.parse(o.body);
          if (c == null) return null;
          return (carried: c.root, own: ownView(c.language, c.day).root);
        };

/// The check of the kind "case" for the moderation store
/// (`ModerationStore.setCheck(ModerationKind.caseFile, …)`). A case is not
/// language-bound (`ModerationKind.languageBound`), so it names no language.
ModerationCheck caseCheck(CaseReading reading,
        {CandidateSet? Function(String language, int day)? ownView,
        SelectionPeriods? periods}) =>
    (Uint8List body) {
      final c = CaseFile.parse(body);
      final view = c == null ? null : ownView?.call(c.language, c.day);
      final refusal = checkCase(body,
          reading: reading, ownView: view, periods: periods);
      return refusal == null
          ? ModerationCheckResult.valid()
          : ModerationCheckResult.refused(refusal);
    };
