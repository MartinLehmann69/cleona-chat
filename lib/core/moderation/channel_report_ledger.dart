/// Which reports count (v4_2 §16.4 "Reports", table rows "Report
/// qualification", "Report rate limit", "Individual-post escalation", "CSAM
/// reporting bond", "CSAM reporter qualification", "Beta network"; §16.6
/// "Abuse protection without person state"; §16.8 "Report rate limit per
/// registered pseudonym"; owner S442 E-14 "O-17 a", E-26 "Q-10 a").
/// Moderation block B4, S443. Formats: `channel_report.dart`,
/// `csam_consumption.dart`.
///
/// ── PURE FUNCTIONS OVER HELD OBJECTS ──────────────────────────────────────
///
/// Every answer here is a function of what a holder holds — the reports and
/// consumption objects with their attestations, the registrations with
/// their minutes — and, for the escalation of an individual-post report
/// only, of a minute the caller hands in. Nothing starts a clock and
/// nothing is sent (CLAUDE.md rule 5). "Every observer that holds the same
/// reports counts the same quantity" (§16.8): each list has a fixed order —
/// by the minute an object's age counts from (§16.0, the earliest of two
/// attestations under different witness keys), then by its SHA-256.
///
/// ── WHAT CREDITS A REPORT ─────────────────────────────────────────────────
///
///   1. valid: canonical format and signature (`ChannelReport.read`), and
///      an age (≥ 2 attestations under different witness keys);
///   2. qualified at its age: the reporter's role pseudonym is registered,
///      not lapsed, and at least 7 days old (beta 2 minutes) — for CSAM 30
///      days (beta 6 minutes) and the over-18 flag (§16.4, §16.6);
///   3. within the rate: of the qualified reports of one pseudonym whose
///      age lies in one UTC day — in the beta network one selection period
///      of 2 minutes (§16.4 "Beta network", owner S444 E-12 F-26 b) —, the
///      first 5 count (§16.8);
///   4. not under a bond: no consumption object of the same pseudonym
///      other than the report's own whose age lies in the 7 days (beta 2
///      minutes) up to the report's age (§16.6: "credits a report only if
///      no further such object exists for the same pseudonym within the
///      last 7 days" — "in all categories");
///   5. CSAM: it carries its own consumption object (§16.6 "every CSAM
///      report carries along an object");
///   6. individual-post report: it counts toward the channel report
///      counter only once its age is ≥ 7 days (beta 3 minutes) at the
///      caller's minute and no resolution object settles it (§16.4) — from
///      then on its minute in the case is the minute of escalation.
///
/// "Exactly one report per pseudonym counts per channel and category" and
/// "a report carried in a closed case is spent" (Q-10 a) are the case's
/// part (`case_assembly.dart`: one per pseudonym, the oldest; spent reports
/// skipped) — not repeated here.
library;

import 'dart:typed_data';

import 'package:cleona/core/moderation/case_assembly.dart'
    show CaseReading, CaseReportFacts, attestedReportMinute;
import 'package:cleona/core/moderation/case_candidates.dart';
import 'package:cleona/core/moderation/case_file.dart' show CarriedReport;
import 'package:cleona/core/moderation/channel_report.dart';
import 'package:cleona/core/moderation/csam_consumption.dart';
import 'package:cleona/core/moderation/merkle.dart' show compareBytes;
import 'package:cleona/core/moderation/moderation_config.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;
import 'package:mycelium/durable_attestation.dart'
    show attestationMinuteOf, attestedStart;

/// The holder's registry view: the registration of [pseudonym] with its
/// minutes (B5/B11), or `null` if it holds none.
typedef ReporterRegistry = CandidateRegistration? Function(
    Uint8List pseudonym);

/// A report that counts, with the minute its age counts from and the
/// minute it counts toward the channel counter from.
class CreditedReport {
  final ChannelReport report;
  final CarriedReport held;

  /// The minute the report's age counts from (§16.0).
  final int minute;

  /// [minute] for a channel report; for an individual-post report the
  /// minute of its escalation.
  final int countsFrom;

  CreditedReport._(this.report, this.held, this.minute, this.countsFrom);
}

/// The minute an object of age [minute] reaches [after] — in whole UTC days
/// live, in minutes beta (§16.0 "The attestation").
int _minuteAfter(int minute, Duration after, RegistrationAges ages) =>
    attestationMinuteOf(
        attestedStart(minute, inMinutes: ages.ageInMinutes).add(after));

/// [minute] for a channel report, the minute of escalation for an
/// individual-post report.
int countsFromMinute(ChannelReport r, int minute,
        {ReportRules? rules, RegistrationAges? ages}) =>
    r.type == ReportType.channel
        ? minute
        : _minuteAfter(minute, (rules ?? ReportRules.active).escalation,
            ages ?? RegistrationAges.active);

/// Whether [reg] qualifies a CSAM reporter at [minute] (§16.6: over-18
/// declaration and "≥ 30 days"): its age runs from the minute the
/// declaration counts from (§16.5).
bool _csamQualified(CandidateRegistration reg, int minute, RegistrationAges a) {
  final since = reg.over18SinceAt(minute);
  if (since == null) return false;
  final renewed = reg.renewedAtMinute < since ? since : reg.renewedAtMinute;
  return RegistrationStatus.attested(
          registeredSinceMinute: since,
          renewedAtMinute: renewed,
          now: attestedStart(minute, inMinutes: a.ageInMinutes),
          ages: a)!
      .qualifiesForCsamReport;
}

/// Whether [reg] qualifies the signer of [r] at the report's age [minute]
/// (§16.4 "Report qualification", §16.6 "CSAM reporter qualification").
bool reporterQualified(ChannelReport r, CandidateRegistration reg, int minute,
    {RegistrationAges? ages}) {
  final a = ages ?? RegistrationAges.active;
  if (bytesToHex(reg.registration.pseudonym) != bytesToHex(r.pseudonym)) {
    return false;
  }
  if (r.category == ReportCategory.illegalCSAM) {
    return _csamQualified(reg, minute, a);
  }
  return RegistrationStatus.attested(
          registeredSinceMinute: reg.ageStartMinute,
          renewedAtMinute: reg.renewedAtMinute,
          now: attestedStart(minute, inMinutes: a.ageInMinutes),
          ages: a)!
      .effective;
}

/// What this device can say about the reporter of a report at its age.
enum ReporterStanding { qualified, unknown, notQualified }

/// [reg] `null`: the registration, or its age, is not held here — unknown,
/// never a refusal. [ReporterStanding.notQualified] is none either: an
/// earlier attestation that arrives later can still change it.
ReporterStanding reporterStanding(
        ChannelReport r, CandidateRegistration? reg, int minute,
        {RegistrationAges? ages}) =>
    reg == null
        ? ReporterStanding.unknown
        : reporterQualified(r, reg, minute, ages: ages)
            ? ReporterStanding.qualified
            : ReporterStanding.notQualified;

/// The reading of a case (B5) WITHOUT the holdings of the rate and the
/// bond: format, signature and the minute — what a drawn juror can check
/// from the case alone. With [registry] also the qualification. An
/// individual-post report counts from its escalation (its minute in the
/// case); whether a resolution object settles it is not checkable here.
CaseReading reportCaseReading(
    {ReporterRegistry? registry, ReportRules? rules, RegistrationAges? ages}) {
  final ru = rules ?? ReportRules.active;
  final a = ages ?? RegistrationAges.active;
  return CaseReading(
    report: (Uint8List frame) => ChannelReport.read(frame)?.facts,
    ageMinute: (Uint8List frame, List<Uint8List> attestations) {
      final r = ChannelReport.read(frame);
      final m = attestedReportMinute(frame, attestations);
      if (r == null || m == null) return null;
      if (registry != null) {
        final reg = registry(r.pseudonym);
        if (reg == null || !reporterQualified(r, reg, m, ages: a)) return null;
      }
      return countsFromMinute(r, m, rules: ru, ages: a);
    },
  );
}

class _Seen {
  final ChannelReport report;
  final CarriedReport held;
  final int minute;
  _Seen(this.report, this.held, this.minute);
}

/// The credited reports of a holder's holdings.
class ReportLedger {
  /// Every credited report, oldest first (minute, then hash).
  final List<CreditedReport> credited;

  /// Why a held report does not count (hex SHA-256 → reason) — for the
  /// smoke and the log; never sent.
  final Map<String, String> denied;

  ReportLedger._(this.credited, this.denied);

  /// [reports], [consumptions]: the held reports and consumption objects
  /// with their attestations (any channel). [registry]: the registry view.
  /// [nowMinute]: the caller's minute — only for the escalation of
  /// individual-post reports; without it none escalates. [resolved]: whether
  /// a valid resolution object settles the report with this SHA-256 (§16.3;
  /// not built yet — without it none is settled).
  factory ReportLedger.of({
    required Iterable<CarriedReport> reports,
    Iterable<CarriedReport> consumptions = const [],
    required ReporterRegistry registry,
    int? nowMinute,
    bool Function(Uint8List reportHash)? resolved,
    ReportRules? rules,
    RegistrationAges? ages,
  }) {
    final ru = rules ?? ReportRules.active;
    final a = ages ?? RegistrationAges.active;
    final denied = <String, String>{};
    DateTime start(int m) => attestedStart(m, inMinutes: a.ageInMinutes);

    // 1. Valid and aged, one object once (the earliest minute it shows).
    final seen = <String, _Seen>{};
    for (final h in reports) {
      final key = bytesToHex(h.hash);
      final r = ChannelReport.read(h.object);
      if (r == null) {
        denied[key] = 'invalid report';
        continue;
      }
      final m = attestedReportMinute(h.object, h.attestations);
      if (m == null) {
        denied[key] = 'no age yet';
        continue;
      }
      final prior = seen[key];
      if (prior == null || m < prior.minute) seen[key] = _Seen(r, h, m);
    }
    final ordered = seen.values.toList()
      ..sort((x, y) {
        final c = x.minute.compareTo(y.minute);
        return c != 0 ? c : compareBytes(x.held.hash, y.held.hash);
      });

    // The consumption objects: per pseudonym (start of age, report named).
    final bonds = <String, List<(DateTime, String)>>{};
    final bondSeen = <String>{};
    for (final h in consumptions) {
      final c = CsamConsumption.read(h.object);
      if (c == null || !bondSeen.add(bytesToHex(h.hash))) continue;
      final m = attestedReportMinute(h.object, h.attestations);
      if (m == null) continue;
      (bonds[bytesToHex(c.pseudonym)] ??= [])
          .add((start(m), bytesToHex(c.report)));
    }

    final perDay = <String, int>{};
    final credited = <CreditedReport>[];
    for (final s in ordered) {
      final r = s.report;
      final key = bytesToHex(s.held.hash);
      final p = bytesToHex(r.pseudonym);
      // 2. Qualified at its age.
      final reg = registry(r.pseudonym);
      if (reg == null) {
        denied[key] = 'reporter not registered';
        continue;
      }
      if (!reporterQualified(r, reg, s.minute, ages: a)) {
        denied[key] = 'reporter not qualified at the report\'s age';
        continue;
      }
      // 3. The rate: the first 5 of a UTC day (beta: of a 2-minute period).
      final dayKey = '$p/${ru.ratePeriods.periodOf(s.minute)}';
      final n = perDay[dayKey] = (perDay[dayKey] ?? 0) + 1;
      if (n > ReportRules.perDay) {
        denied[key] = 'beyond ${ReportRules.perDay} reports that day';
        continue;
      }
      // 4. The bond: a further consumption object up to the report's age.
      final at = start(s.minute);
      final own = bonds[p] ?? const [];
      final locked = own.any((b) =>
          b.$2 != key && !b.$1.isAfter(at) && at.isBefore(b.$1.add(ru.bond)));
      if (locked) {
        denied[key] = 'under a CSAM reporting bond';
        continue;
      }
      // 5. A CSAM report carries its own consumption object.
      if (r.category == ReportCategory.illegalCSAM &&
          !own.any((b) => b.$2 == key)) {
        denied[key] = 'CSAM report without its consumption object';
        continue;
      }
      // 6. An individual-post report counts once escalated.
      final from = countsFromMinute(r, s.minute, rules: ru, ages: a);
      if (r.type == ReportType.post) {
        if (nowMinute == null || from > nowMinute) {
          denied[key] = 'individual-post report not escalated';
          continue;
        }
        if (resolved != null && resolved(s.held.hash)) {
          denied[key] = 'settled by a resolution object';
          continue;
        }
      }
      credited.add(CreditedReport._(r, s.held, s.minute, from));
    }
    return ReportLedger._(List.unmodifiable(credited), denied);
  }

  late final Set<String> _creditedHex = {
    for (final c in credited) bytesToHex(c.held.hash),
  };

  /// Whether the report with this SHA-256 counts.
  bool counts(Uint8List reportHash) =>
      _creditedHex.contains(bytesToHex(reportHash));

  /// The credited reports of [channelId] and [category], oldest first, one
  /// per pseudonym (its oldest) — the count of §16.4 before the case and of
  /// the CSAM quorums (§16.6), with [spent] (hex SHA-256 of the reports of
  /// closed cases, Q-10 a) left out.
  List<CreditedReport> countedFor(Uint8List channelId, ReportCategory category,
      {Set<String> spent = const {}}) {
    final ch = bytesToHex(channelId);
    final byPseudonym = <String>{};
    final out = [
      for (final c in credited)
        if (bytesToHex(c.report.channelId) == ch &&
            c.report.category == category &&
            !spent.contains(bytesToHex(c.held.hash)))
          c,
    ]..sort((x, y) {
        final d = x.countsFrom.compareTo(y.countsFrom);
        return d != 0 ? d : compareBytes(x.held.hash, y.held.hash);
      });
    return [
      for (final c in out)
        if (byPseudonym.add(bytesToHex(c.report.pseudonym))) c,
    ];
  }

  /// The reading of the case (B5) over these holdings: a report is read
  /// only if it counts; its minute is taken from the attestations the case
  /// carries (an individual-post report: the minute of escalation).
  CaseReading caseReading({ReportRules? rules, RegistrationAges? ages}) {
    final ru = rules ?? ReportRules.active;
    final a = ages ?? RegistrationAges.active;
    ChannelReport? countedReport(Uint8List frame) {
      final r = ChannelReport.read(frame);
      return r != null && counts(r.hash) ? r : null;
    }

    CaseReportFacts? facts(Uint8List frame) => countedReport(frame)?.facts;
    return CaseReading(
      report: facts,
      ageMinute: (Uint8List frame, List<Uint8List> attestations) {
        final r = countedReport(frame);
        final m = attestedReportMinute(frame, attestations);
        if (r == null || m == null) return null;
        return countsFromMinute(r, m, rules: ru, ages: a);
      },
    );
  }
}

// ── Before reporting: the reporter's own device ───────────────────────────

/// Why the own device does not file a report now.
enum ReportRefusal {
  /// The role pseudonym has no registration with an age yet.
  notRegistered,

  /// Registered, but younger than 7 days (beta 2 minutes), or lapsed.
  tooYoung,

  /// CSAM: younger than 30 days (beta 6 minutes) or without the over-18
  /// flag.
  notQualifiedForCsam,

  /// 5 reports of this pseudonym already in this UTC day (beta: in this
  /// 2-minute period, [ReportRules.ratePeriods]).
  dailyLimit,

  /// A CSAM report of this pseudonym less than 7 days (beta 2 minutes) ago.
  bond,

  /// A report of this pseudonym on this channel and category (or this post)
  /// still counts: a further one counts only after the case is closed.
  alreadyCounting,
}

/// One of the device's own objects with the minute its age counts from, or
/// `null` while it has no age yet (then the caller's minute stands in).
typedef OwnObject<T> = ({T object, int? minute});

/// Whether the own device may file a report of [type], [channelId],
/// [category] (and [post]) at [nowMinute]; `null` if it may. A pure check
/// of the own holdings — the network counts the same way (the ledger), so
/// a refused report would not count anyway.
ReportRefusal? ownReportRefusal({
  required CandidateRegistration? registration,
  required ReportType type,
  required Uint8List channelId,
  required ReportCategory category,
  Uint8List? post,
  required Iterable<OwnObject<ChannelReport>> ownReports,
  Iterable<OwnObject<CsamConsumption>> ownConsumptions = const [],
  Set<String> spent = const {},
  required int nowMinute,
  ReportRules? rules,
  RegistrationAges? ages,
}) {
  final ru = rules ?? ReportRules.active;
  final a = ages ?? RegistrationAges.active;
  DateTime start(int m) => attestedStart(m, inMinutes: a.ageInMinutes);
  if (registration == null) return ReportRefusal.notRegistered;
  final s = RegistrationStatus.attested(
      registeredSinceMinute: registration.ageStartMinute,
      renewedAtMinute: registration.renewedAtMinute,
      now: start(nowMinute),
      ages: a)!;
  if (!s.effective) return ReportRefusal.tooYoung;
  if (category == ReportCategory.illegalCSAM &&
      !_csamQualified(registration, nowMinute, a)) {
    return ReportRefusal.notQualifiedForCsam;
  }
  final rate = ru.ratePeriods;
  final today = rate.periodOf(nowMinute);
  final reports = ownReports.toList();
  final todayCount = reports
      .where((o) => rate.periodOf(o.minute ?? nowMinute) == today)
      .length;
  if (todayCount >= ReportRules.perDay) return ReportRefusal.dailyLimit;
  final at = start(nowMinute);
  for (final c in ownConsumptions) {
    final from = start(c.minute ?? nowMinute);
    if (!from.isAfter(at) && at.isBefore(from.add(ru.bond))) {
      return ReportRefusal.bond;
    }
  }
  final ch = bytesToHex(channelId);
  for (final o in reports) {
    final r = o.object;
    if (r.type != type ||
        bytesToHex(r.channelId) != ch ||
        r.category != category ||
        spent.contains(bytesToHex(r.hash))) {
      continue;
    }
    if (type == ReportType.channel ||
        (post != null && bytesToHex(r.post!) == bytesToHex(post))) {
      return ReportRefusal.alreadyCounting;
    }
  }
  return null;
}

/// The sequence of the next own report of [type] on [channelId] and
/// [category]: one more than the highest so far, 0 for the first — so a
/// report anew after a closed case is a new object (`channel_report.dart`).
int nextReportSequence(Iterable<ChannelReport> ownReports, ReportType type,
    Uint8List channelId, ReportCategory category) {
  final ch = bytesToHex(channelId);
  var next = 0;
  for (final r in ownReports) {
    if (r.type == type &&
        bytesToHex(r.channelId) == ch &&
        r.category == category &&
        r.sequence >= next) {
      next = r.sequence + 1;
    }
  }
  return next;
}
