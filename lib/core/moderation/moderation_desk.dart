/// The moderation desk of this device (v4_2 §16.0, §16.4 "Pull instead of
/// push", "A verdict on a phone", "Reports"; §16.5 "Feed-in"; §28.8
/// "Logging requirement"). Plan S444 K3, step S4; owner E-19 "Planen und
/// direkt im Anschluß bauen", E-22 "a".
///
/// ONE per device, built with the device's [SystemChannelHub]
/// (`SystemChannelHub.forDevice`). It connects the libraries of the blocks
/// B2–B13 to the holdings ([ModerationStore]) and the transport:
///
///   * THE CHECKS — every kind of the moderation channel gets its check
///     ([ModerationStore.setCheck]); before this, no kind had one and the
///     store held nothing ("no check for … yet"). A registration is checked
///     on its key and self-signature (§16.5 "Key validity"); a directory
///     entry at its age against this holder's registry view (§16.3, D-148);
///     a case with this holder's candidate set and root (§16.4
///     "Verifiability of the selection"); a vote, a verdict and a closure
///     whole when the case is held here; the rest structurally and by
///     signature, as each block decided.
///   * THE CANDIDATE VIEW — [candidates] builds the candidate set of a
///     language and selection period from the held registrations and their
///     lineage (`RegistrationLineage.candidateMinutes`): what a change ADDED
///     counts only from the age of the newest generation (§16.5, owner
///     E-22 "a").
///   * WAITING DIRECTORY ENTRIES — once a registration arrives or gets its
///     age, every entry waiting for that publisher is released
///     ([ModerationStore.releaseAwaiting]).
///   * THE JUROR PULL — [JurorPull] attached and restored; a held case head
///     pulls on a phone, a held case forms the template, every naming of a
///     pulled case counts as a holder ([JurorPull.named]).
///   * A VERDICT AND ITS CASE — a verdict, a closure with proof or a
///     plausibility verdict with votes is checked whole against its case
///     ([checkVerdictWithCase]) as soon as both are held here, whichever
///     came first; the result stays with it
///     ([ModerationStore.markChecked]). Until then it has no effect
///     ([verdictEffective]) and ends no procedure
///     ([ModerationStore.endsOnlyChecked]). A phone fetches the case once for
///     it ([ModerationStore.fetchForVerdict]) and puts it back ("not held")
///     once checked ([ModerationStore.verdictChecked]).
///   * OWN OBJECTS — [feedIn] (report, consumption object, vote: whole in
///     the cover stream) and [deposit] (every other kind, a registration
///     included, D-212:
///     `0x90`, unbundled) with their follow-up in [ModerationDeposits]: a
///     report is fed in again at the edges until two other nodes named it, a
///     deposit is sent again at the edges until two holders acknowledged it.
///     An object this device already holds from the network is not deposited
///     again (plan S444 §3 S4).
///   * THE PROCEDURE — [evaluate] (set by the procedure, building block K4)
///     is asked at every arrival, edge and opening; what it returns is
///     deposited.
///   * EVENT LINES (§28.8) — `report-created` and `vote-cast` for the own
///     reports and votes; `request-drawn` writes the juror pull.
///
/// No traffic of its own and no clock (CLAUDE.md rule 5): every call answers
/// an event the device already has — an object held, an identifier named, an
/// edge of §16.0, the user's action.
library;

import 'dart:typed_data';

import 'package:cleona/core/channels/system_channel_hub.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/moderation/case_assembly.dart'
    show CaseReading, attestedReportMinute, caseCheck, checkCase;
import 'package:cleona/core/moderation/case_candidates.dart';
import 'package:cleona/core/moderation/case_file.dart'
    show CarriedReport, CaseFile;
import 'package:cleona/core/moderation/case_head.dart';
import 'package:cleona/core/moderation/channel_report.dart'
    show ChannelReport, reportCheck;
import 'package:cleona/core/moderation/channel_report_ledger.dart'
    show reportCaseReading, reporterStanding;
import 'package:cleona/core/moderation/consequences.dart'
    show ActionVerdict, ConsequencePeriods, EntryVersion, HeldObjection,
        objectionTimely, tombstoneCheck;
import 'package:cleona/core/moderation/csam_consumption.dart'
    show consumptionCheck;
import 'package:cleona/core/moderation/csam_objects.dart'
    show CsamAppeal, CsamObjectType, CsamQuorumObject, CsamReading,
        PlausibilityCase, PlausibilityVerdictObject, checkCsamQuorumObject,
        csamCheck, csamTypeOf;
import 'package:cleona/core/moderation/csam_procedure.dart'
    show appealedReports, checkPlausibilityVerdictWithCase,
        csamReportsSeenLine, heldPlausibilityCaseLookup,
        plausibilityDrawRefusal;
import 'package:cleona/core/moderation/directory_entry.dart';
import 'package:cleona/core/moderation/jury_vote.dart';
import 'package:cleona/core/moderation/juror_pull.dart';
import 'package:cleona/core/moderation/moderation_config.dart'
    show JuryConsequence;
import 'package:cleona/core/moderation/moderation_cover.dart';
import 'package:cleona/core/moderation/moderation_deposits.dart';
import 'package:cleona/core/moderation/moderation_events.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_procedure.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/moderation/objection.dart'
    show Objection, heldObjectionOf, objectionCheck;
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/moderation/resolution.dart' show resolutionCheck;
import 'package:cleona/core/moderation/verdict.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex, hexToBytes;
import 'package:mycelium/durable_attestation.dart' show attestedStart;
import 'package:mycelium/durable_id.dart';

/// What asks the procedure (building block K4) to look again.
enum ModerationTriggerKind {
  /// An object of the moderation channel is held here (fetched, deposited,
  /// taken from the cover stream, or built here).
  kept,

  /// An edge of §16.0 (start, network change, a new neighbour).
  edge,

  /// The user opened the channel search, the requests tab or the report
  /// dialog (§16.0).
  opened,
}

/// One event for the procedure: its kind and, for [ModerationTriggerKind.kept],
/// the object. [again]: the cover stream brought an object this desk has seen
/// from it before, with the age it had then — by itself no news.
class ModerationTrigger {
  final ModerationTriggerKind kind;
  final ModerationObject? object;
  final bool again;

  const ModerationTrigger._(this.kind, this.object) : again = false;
  const ModerationTrigger.edge() : this._(ModerationTriggerKind.edge, null);
  const ModerationTrigger.opened()
      : this._(ModerationTriggerKind.opened, null);
  const ModerationTrigger.kept(ModerationObject this.object,
      {this.again = false})
      : kind = ModerationTriggerKind.kept;
}

class ModerationDesk {
  final SystemChannelHub hub;
  final ModerationStore store;
  final ModerationDeposits own;
  final SelectionPeriods periods;
  final RegistrationAges ages;
  final CaseNaming naming;
  final DateTime Function() _now;
  final CLogger _log;
  late final JurorPull pull;

  /// The role pseudonyms of this device's identities (one per identity,
  /// §16.5) — set by the service (building block K5).
  Iterable<JurorSelf> Function() selves = () => const [];

  /// A request was drawn (§16.4): the locally computed template — set by
  /// the service (`jurorTemplateFormed`, building block K5).
  void Function(JurorTemplate t)? onTemplate;

  /// The case with this ID yields to another placement of its procedure
  /// (§16.4 "The case") — set by the service (`jurorCaseWithdrawn`).
  void Function(Uint8List caseId)? onWithdrawn;

  /// The procedure (building block K4): asked at every arrival, edge and
  /// opening; the objects it returns are deposited ([deposit]).
  List<ModerationObject> Function(ModerationTrigger t)? evaluate;

  /// The case reading of this device: format, signature and the minute of
  /// each carried report (§16.4 "The case"). Without the registry view —
  /// whether a carried report's reporter qualified is the tally's question,
  /// and refusing a case for a registration not held YET would reject it
  /// for good (§16.0 "Rejected identifiers").
  late final CaseReading reading = reportCaseReading(ages: ages);

  static final Expando<ModerationDesk> _ofHub = Expando('moderation-desk');

  /// The desk of [hub], once built ([attach]).
  static ModerationDesk? of(SystemChannelHub hub) => _ofHub[hub];

  /// Builds the desk of [hub] once; `null` for a hub without the moderation
  /// channel (the probes of the system channels).
  static ModerationDesk? attach(SystemChannelHub hub,
      {DateTime Function()? clock,
      String? profileDir,
      SelectionPeriods? periods,
      RegistrationAges? ages}) {
    final store = hub.moderation;
    if (store == null) return null;
    final held = _ofHub[hub];
    if (held != null) return held;
    final desk = _ofHub[hub] = ModerationDesk._(hub, store,
        clock: clock, profileDir: profileDir, periods: periods, ages: ages);
    // The procedure (plan S444 K4) hangs itself on [evaluate]: with it the
    // forming of cases is on (owner E-25).
    ModerationProcedure.attach(desk, clock: clock, profileDir: profileDir);
    return desk;
  }

  ModerationDesk._(this.hub, this.store,
      {DateTime Function()? clock,
      String? profileDir,
      SelectionPeriods? periods,
      RegistrationAges? ages})
      : own = ModerationDeposits(db: hub.db, clock: clock, profileDir: profileDir),
        periods = periods ?? SelectionPeriods.active,
        ages = ages ?? RegistrationAges.active,
        naming = CaseNaming.standard,
        _now = clock ?? DateTime.now,
        _log = CLogger.get('moderation', profileDir: profileDir) {
    _hookChecks();
    pull = JurorPull(
        phone: store.phone,
        selves: () => selves(),
        candidates: (language, day) => candidates(language, day).recordIds,
        naming: naming,
        onTemplate: (t) => onTemplate?.call(t),
        onWithdrawn: (id) => onWithdrawn?.call(id),
        appealedReportsOf: _appealedReports,
        nowMinute: () => _nowMinute,
        profileDir: profileDir);
    _checkStock();
    pull.restore(store);
    hub.stock.onNamed = named;
  }

  int get _nowMinute =>
      _now().toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;

  // ── The checks ──────────────────────────────────────────────────────

  void _hookChecks() {
    store
      ..setCheck(ModerationKind.registration, _registrationCheck)
      ..setAgedCheck(ModerationKind.directoryEntry,
          directoryEntryCheck(registryView: _registryView))
      ..setCheck(ModerationKind.report, reportCheck())
      ..setCheck(ModerationKind.consumption, consumptionCheck())
      ..setCheck(ModerationKind.caseHead, caseHeadCheck())
      ..setCheck(ModerationKind.caseFile,
          caseCheck(reading, ownView: _ownView, periods: periods))
      ..setCheck(
          ModerationKind.vote,
          (body) => JuryVote.moderationCheck(body,
              caseLookup: (id) => heldCase(id)?.ref))
      ..setCheck(ModerationKind.verdict, verdictCheck(caseLookup: heldCase))
      ..setCheck(ModerationKind.closure, closureCheck(caseLookup: heldCase))
      ..setCheck(ModerationKind.tombstone, tombstoneCheck())
      ..setCheck(
          ModerationKind.csam,
          csamCheck(
              reading: csamReading,
              caseRefusal: plausibilityDrawRefusal,
              caseLookup: heldPlausibilityCaseLookup(
                  () => store.heldOf(ModerationKind.csam))))
      ..setCheck(ModerationKind.objection, objectionCheck())
      ..setCheck(ModerationKind.resolution, resolutionCheck())
      ..caseRoots = _caseRoots
      ..endsOnlyChecked = true
      ..onLeaving = _leaving;
  }

  /// Stock from an earlier run or version: every held, unchecked verdict
  /// whose case is held is checked once (§16.4 "A verdict on a phone").
  /// Each held case is parsed once.
  void _checkStock() {
    final cases = <String, List<Uint8List>>{}; // procedure id → frames
    for (final c in store.heldOf(ModerationKind.caseFile)) {
      final f = CaseFile.parse(c.body);
      if (f != null) (cases[bytesToHex(naming.caseId(f))] ??= []).add(c.bytes);
    }
    for (final kind in const [ModerationKind.verdict, ModerationKind.closure]) {
      for (final o in store.heldOf(kind)) {
        if (store.isChecked(o.hash) || _caseToCheck(o) == null) continue;
        for (final frame in cases[_procedureOf(o)] ?? const <Uint8List>[]) {
          if (_settle(o, frame)) break;
        }
      }
    }
    for (final o in store.heldOf(ModerationKind.csam)) {
      if (csamTypeOf(o.body) == CsamObjectType.plausibilityVerdict) {
        _verdictHeld(o);
      }
    }
    _checkHeldCases();
  }

  /// The state of the rules a case of the stock is checked under. Raised with
  /// every change that makes [checkCase] or [plausibilityDrawRefusal] refuse
  /// more: the next start then checks the whole stock again.
  static const int kCaseRules = 1;

  /// The cases among the stock, checked again as at admission: an earlier
  /// version may have held one its admission did not check yet. Only what
  /// the bytes alone decide — no own view, no registry, no clock (§16.0
  /// "Rejected identifiers": for good). After the verdicts, so that the
  /// verdict of a case that does not hold is refused with it and does not
  /// stay unchecked. Each once per state of the rules ([kCaseRules]).
  void _checkHeldCases() {
    final watch = Stopwatch()..start();
    var cases = 0, gone = 0;
    void check(ModerationObject o, String what, String? Function() refusal) {
      if (store.caseRulesOf(o.hash) == kCaseRules) return;
      cases++;
      final why = refusal();
      if (why == null) {
        store.markCaseRules(o.hash, kCaseRules);
      } else if (store.rejectHeld(o.hash, '$what: $why')) {
        gone++;
      }
    }

    for (final o in store.heldOf(ModerationKind.csam)) {
      if (csamTypeOf(o.body) != CsamObjectType.plausibilityCase) continue;
      final c = PlausibilityCase.parse(o.body);
      if (c == null) continue;
      check(o, 'plausibility case', () => plausibilityDrawRefusal(c));
    }
    for (final o in store.heldOf(ModerationKind.caseFile)) {
      check(o, 'case',
          () => checkCase(o.body, reading: reading, periods: periods));
    }
    _log.info('moderation: stock checked — $cases case(s), $gone rejected, '
        '${watch.elapsedMilliseconds} ms');
  }

  /// §16.5 "Key validity": a valid point and a verifying self-signature;
  /// the object's languages are its own.
  static ModerationCheckResult _registrationCheck(Uint8List body) {
    final r = Registration.parse(body);
    if (r == null) {
      return const ModerationCheckResult.refused('malformed registration');
    }
    final c = r.verify();
    if (c != RegistrationCheck.valid) {
      return ModerationCheckResult.refused('registration: ${c.name}');
    }
    return ModerationCheckResult.valid(languages: r.languages);
  }

  /// Whether this device holds the registrations of [language]: a desktop
  /// all, a phone those of its languages (§16.0 "Holders").
  bool holdsLanguage(String language) =>
      !store.phone || store.holdLanguages.contains(language.toLowerCase());

  /// The candidate set of a case's language and period, where this device
  /// holds that language's registrations; else `null` (no tolerance check).
  CandidateSet? _ownView(String language, int day) =>
      holdsLanguage(language) ? candidates(language, day) : null;

  ({Uint8List carried, Uint8List own})? _caseRoots(ModerationObject o) {
    if (o.kind != ModerationKind.caseFile) return null;
    final c = CaseFile.parse(o.body);
    if (c == null) return null;
    return (carried: c.root, own: candidates(c.language, c.day).root);
  }

  /// The registry view for directory entries (D-148): the owner's held
  /// registration naming the channel's language, with its state at the
  /// entry's age; a registration without an age counts as not held, so the
  /// entry waits for its age ([_registryChanged] releases it).
  DirectoryOwnerLookup? _registryView(String language) {
    if (!holdsLanguage(language)) return null;
    return (Uint8List publisher, int? atMinute) {
      final l = store.registrationLineageOf(publisher);
      final since = l?.languageSinceMinute(language);
      if (l == null || since == null) return null;
      final renewed = l.renewedAtMinute ?? since;
      final at = atMinute == null
          ? _now().toUtc()
          : attestedStart(atMinute, inMinutes: ages.ageInMinutes);
      final status = RegistrationStatus.attested(
          registeredSinceMinute: since,
          renewedAtMinute: renewed < since ? since : renewed,
          now: at,
          ages: ages);
      return status == null ? null : (registration: l.current, status: status);
    };
  }

  /// The report [reportHash] (SHA-256) as this device holds it, with its
  /// attestations — the reading of the CSAM objects (§16.6).
  late final CsamReading csamReading = CsamReading(
      report: (Uint8List reportHash) {
        final id16 = _id16(reportHash);
        final frame = store.objectOf(id16);
        if (frame == null) return null;
        final carried = CarriedReport(frame, [
          for (final a in store.attestationsOf(_durableId(id16))) a.bytes,
        ]);
        return bytesToHex(carried.hash) == bytesToHex(reportHash)
            ? carried
            : null;
      },
      ageMinute: attestedReportMinute,
      standing: (r, minute) => reporterStanding(
          r, reporterRegistration(r.pseudonym), minute,
          ages: ages));

  /// The reporter's registration with its minutes (the report ledger's
  /// view, §16.4 "Report qualification"); `null`: not held with an age.
  CandidateRegistration? reporterRegistration(Uint8List pseudonym) {
    final l = store.registrationLineageOf(pseudonym);
    final start = l?.ageStartMinute;
    if (l == null || start == null) return null;
    final renewed = l.renewedAtMinute ?? start;
    return CandidateRegistration(
        l.current, start, renewed < start ? start : renewed,
        over18Since: (m) => l.over18SinceAt(m, ages));
  }

  /// The language of the held directory entry of [channelId], or `null`
  /// (§16.6 "The language follows from the channel's directory entry").
  String? channelLanguage(Uint8List channelId) {
    final o = store.directoryEntryOf(bytesToHex(channelId));
    return o == null ? null : DirectoryEntry.parse(o.body)?.language;
  }

  // ── The candidate view (§16.4, §16.5 E-22) ───────────────────────────

  /// Read from the store at every call, never cached: an own registration
  /// the cover stream releases, and an attestation this device writes
  /// itself, reach the store without passing the hub's stock, so a cache
  /// would miss them (measured in `smoke_moderation_desk` A).
  List<RegistrationLineage> get _heldLineages => [
        for (final o in store.heldOf(ModerationKind.registration))
          ?_lineageOf(o),
      ];

  RegistrationLineage? _lineageOf(ModerationObject o) {
    final r = Registration.parse(o.body);
    return r == null ? null : store.registrationLineageOf(r.pseudonym);
  }

  /// The candidates of [language] for selection period [period] among the
  /// registrations this device holds — each by the minutes its lineage
  /// gives for that language (E-22: an added language or opt-in counts from
  /// the age of the newest generation).
  CandidateSet candidates(String language, int period) {
    final lang = language.toLowerCase();
    return CandidateSet.of(
        language: lang,
        period: period,
        registrations: [
          for (final l in _heldLineages)
            if (l.candidateMinutes(lang) case final m?)
              CandidateRegistration(l.current, m.since, m.renewedAt),
        ],
        periods: periods,
        ages: ages);
  }

  /// Pseudonyms whose waiting directory entries were released this run.
  final Set<String> _released = {};

  /// A registration arrived or its attestations changed: once its pseudonym
  /// has an age the entries waiting for that publisher are released (§16.0
  /// "Not held": "the missing registration arrives").
  void _registryChanged(Registration r) {
    final key = bytesToHex(r.pseudonym);
    if (_released.contains(key)) return;
    if (store.registrationLineageOf(r.pseudonym)?.ageStartMinute == null) {
      return;
    }
    _released.add(key);
    final n = store.releaseAwaiting(r.pseudonym);
    if (n > 0) {
      _log.info('moderation: $n directory entr${n == 1 ? 'y' : 'ies'} '
          'released for publisher ${key.substring(0, 8)}');
    }
  }

  // ── The case as this device holds it ─────────────────────────────────

  /// The case of procedure [caseId] this device holds — its latest round —
  /// with its view ([caseRefOf]): the age of the case for round 0, the age
  /// of the case head of each later round. `null` while it holds none or
  /// a needed age is not attested yet; the checks then stay structural.
  HeldCase? heldCase(Uint8List caseId) {
    final want = bytesToHex(caseId);
    CaseFile? best;
    for (final o in store.heldOf(ModerationKind.caseFile)) {
      final c = CaseFile.parse(o.body);
      if (c == null || bytesToHex(naming.caseId(c)) != want) continue;
      if (best == null || c.rounds.length > best.rounds.length) best = c;
    }
    if (best == null) return null;
    final start = store.attestedMinuteOf(_id16(best.roundZeroHash));
    if (start == null) return null;
    final starts = <int>[start];
    for (var r = 1; r < best.rounds.length; r++) {
      final m = _headMinute(best.hashOfRound(r));
      if (m == null) return null;
      starts.add(m);
    }
    try {
      return (
        file: best,
        ref: caseRefOf(best,
            caseStartMinute: start, roundStartMinutes: starts, naming: naming)
      );
    } on ArgumentError {
      return null; // a category without a jury consequence
    }
  }

  /// The plausibility case of procedure [caseId] (its round-0 hash) this
  /// device holds — its latest round — with the view its votes are cast and
  /// checked over (§16.6 "Quorum and procedure": the voting mechanics of
  /// §16.4). The view's minutes are 0: a vote's core hash and its ring do
  /// not depend on them (`heldPlausibilityCaseLookup`). `null` while none
  /// is held.
  ({PlausibilityCase c, JuryCaseRef ref})? heldPlausibilityCase(
          Uint8List caseId) =>
      heldPlausibilityCaseLookup(() => store.heldOf(ModerationKind.csam))(
          caseId);

  int? _headMinute(Uint8List caseHash) {
    final want = bytesToHex(caseHash);
    for (final o in store.heldOf(ModerationKind.caseHead)) {
      final h = CaseHead.parse(o.body);
      if (h != null && bytesToHex(h.caseHash) == want) {
        return store.attestedMinuteOf(o.hash);
      }
    }
    return null;
  }

  // ── What an evaluation reads (§5.5 rule 2: a holder's whole objects ride
  //    round after round, so most of what the cover stream brings is held) ──

  /// Moves whenever something an evaluation reads may have changed. ONE
  /// count for all channels: a channel hangs on objects of others (a
  /// reporter's reports elsewhere, consumption objects, registrations). The
  /// procedure skips a repeat ([ModerationTrigger.again]) for a channel it
  /// evaluated at this count and minute. Every place that moves it:
  ///
  ///   * [arrived] — an object that is no repeat;
  ///   * [attested] — an age set or moved, whatever the kind, and an object
  ///     the store let go at its age (`_recheckAged` tells [_leaving] only
  ///     of a refused one);
  ///   * [_reportAttested] — covered by [attested] and the minute compared
  ///     in [arrived] as well;
  ///   * [_lineageAttested] — the ONLY one for a first generation that comes
  ///     after its renewal: the renewal's own minute does not move. Not a
  ///     duplicate;
  ///   * [_seeQuorums] — an object became valid here;
  ///   * [_leaving] — an object leaves, whatever the kind;
  ///   * [deposit] — an own object is held.
  ///
  /// Covered twice today, so no smoke turns red without them:
  /// [_reportAttested], [_seeQuorums], the minute compared in [_seenAgain]
  /// and [_coverSeen] in [_forgetGone]. They stay: each can only add an
  /// evaluation or free memory, never keep one back.
  ///
  /// Whoever lets an evaluation read something else has to count it here.
  /// Time needs no place: the procedure compares the minute itself.
  int get changes => _changes;
  int _changes = 0;

  /// The objects the cover stream brought (hex of the identifier hash) → the
  /// attested minute each had then. At most one per held object: one that
  /// leaves goes here too ([_leaving], [_forgetGone]). Empty on a phone,
  /// which evaluates nothing.
  final Map<String, int?> _coverSeen = {};

  /// How many objects [_coverSeen] remembers — read by the smokes.
  int get coverSeenKept => _coverSeen.length;

  /// Whether [o], taken from the cover stream, came from it before with the
  /// age it has now. Remembers it.
  bool _seenAgain(ModerationObject o) {
    if (store.phone) return false;
    final key = bytesToHex(o.hash);
    final minute = store.attestedMinuteOf(o.hash);
    final again = _coverSeen.containsKey(key) && _coverSeen[key] == minute;
    _coverSeen[key] = minute;
    return again;
  }

  // ── Arrivals (called by the hub's stock) ─────────────────────────────

  /// [frame] of the moderation channel is held or carried here now —
  /// fetched or deposited ([fromNode]: who handed it out), or taken from
  /// the cover stream ([fromCover]).
  void arrived(Uint8List frame, {String? fromNode, bool fromCover = false}) {
    final o = ModerationObject.parse(frame);
    if (o == null) return;
    switch (o.kind) {
      case ModerationKind.registration:
        final r = Registration.parse(o.body);
        if (r != null) _registryChanged(r);
      case ModerationKind.caseHead:
        final h = CaseHead.parse(o.body);
        if (h != null && store.isHeld(o.hash)) pull.headHeld(h);
      case ModerationKind.caseFile:
        if (store.isHeld(o.hash)) {
          pull.caseHeld(frame, fromNode: fromNode);
          _caseForVerdicts(o);
        }
      case ModerationKind.verdict || ModerationKind.closure:
        if (store.isHeld(o.hash)) _verdictHeld(o);
      case ModerationKind.csam:
        if (store.isHeld(o.hash)) {
          switch (csamTypeOf(o.body)) {
            case CsamObjectType.plausibilityCase:
              // §16.6 "Selection and size: identical to the standard
              // procedure": a drawn juror's request (S446 P1).
              pull.plausibilityCaseHeld(frame, fromNode: fromNode);
              _caseForVerdicts(o);
            case CsamObjectType.plausibilityVerdict:
              _verdictHeld(o);
            case CsamObjectType.tempHide || CsamObjectType.quorumProof:
              _seeQuorums(object: o.hash);
            default:
              break;
          }
        }
    }
    final again = fromCover && _seenAgain(o);
    if (!again) _changes++;
    _evaluate(ModerationTrigger.kept(o, again: again));
  }

  /// §16.6: a held temp-hide object or quorum proof is valid here once every
  /// report it names is at hand with its age and every reporter qualified —
  /// on a phone while those reports pass through (§16.0 "Holders": it carries
  /// them for 24 hours). Asked when such an [object] arrives, when a [report]
  /// is attested, and when the registration of a [pseudonym] gains an age —
  /// each time only of the objects that this can help: anyone can sign ten
  /// reports with fresh keys and lay any number of objects over them.
  void _seeQuorums(
      {Uint8List? object, Uint8List? report, Uint8List? pseudonym}) {
    final only = object == null ? null : bytesToHex(object);
    final named = report == null ? null : bytesToHex(report);
    final who = pseudonym == null ? null : bytesToHex(pseudonym);
    for (final o in store.heldOf(ModerationKind.csam)) {
      final key = bytesToHex(o.hash);
      if (only != null && key != only) continue;
      if (store.quorumSeen(o.hash)) continue;
      final waits = _quorumWaits[key];
      if (who != null && waits != null && !waits.contains(who)) continue;
      final q = CsamQuorumObject.parse(o.body);
      if (q == null) continue;
      final ids = [for (final h in q.reportHashes) _id16(h)];
      if (named != null && !ids.any((h) => bytesToHex(h) == named)) continue;
      // Cheap first: no signature is checked before every age is known.
      if (ids.any((h) => store.attestedMinuteOf(h) == null)) continue;
      quorumChecks++;
      final r = checkCsamQuorumObject(q, reading: csamReading);
      if (!r.valid) {
        _quorumWaits[key] = {
          ...r.unregistered.map(bytesToHex),
          ...r.unqualified.map(bytesToHex),
        };
        continue;
      }
      _quorumWaits.remove(key);
      if (store.markQuorumSeen(o.hash)) {
        _changes++;
        _log.info(csamReportsSeenLine(q));
      }
    }
  }

  /// The held temp-hide objects and quorum proofs [_seeQuorums] found not
  /// valid in this run (hex of the identifier hash) → the reporters
  /// (pseudonym, hex) whose registration keeps them from it; empty: something
  /// else does (the order of the reports), which only a report's attestation
  /// changes. One that leaves the holdings leaves here too ([_leaving]).
  final Map<String, Set<String>> _quorumWaits = {};

  /// How many objects [_seeQuorums] checked whole, signatures and all, and
  /// how many it remembers as waiting — read by the smokes.
  int quorumChecks = 0;
  int get quorumsWaiting => _quorumWaits.length;

  /// The attested minute a report (hex of the identifier hash) had when
  /// [_seeQuorums] last asked because of it. A deposit of a held report, or
  /// the same report once more from the cover stream, attests it again
  /// without changing anything an object that names it depends on.
  final Map<String, int> _reportMinute = {};

  /// What the qualification of a reporter (pseudonym, hex) was read from when
  /// [_seeQuorums] last asked because of its registration ([_lineageKey]).
  final Map<String, String> _lineageSeen = {};

  /// How many reports and registrations [_reportMinute] and [_lineageSeen]
  /// remember — read by the smokes.
  int get reportMinutesKept => _reportMinute.length;
  int get lineagesKept => _lineageSeen.length;

  /// A report was attested: its age is new or moved earlier → ask the
  /// objects that name it. Not by `aged`: the hub reports none for an object
  /// from the cover stream.
  void _reportAttested(ModerationObject o) {
    final key = bytesToHex(o.hash);
    final minute = store.attestedMinuteOf(o.hash);
    if (minute == null) {
      _reportMinute.remove(key);
      return;
    }
    if (_reportMinute[key] == minute) return;
    _reportMinute[key] = minute;
    _changes++;
    _seeQuorums(report: o.hash);
  }

  /// A registration was attested, or met its first generation: what the
  /// qualification reads is new → ask the objects that wait for its reporter.
  /// The age counts from the first generation (§16.5 "Age from
  /// attestations"), so the minute of a renewal itself does not tell.
  void _lineageAttested(Uint8List pseudonym) {
    final key = bytesToHex(pseudonym);
    final now = _lineageKey(store.registrationLineageOf(pseudonym));
    if (now == null) {
      _lineageSeen.remove(key);
      return;
    }
    if (_lineageSeen[key] == now) return;
    _lineageSeen[key] = now;
    _changes++;
    _seeQuorums(pseudonym: pseudonym);
  }

  /// Everything [reporterRegistration] and its over-18 minute read from [l];
  /// `null` while the pseudonym has no age.
  static String? _lineageKey(RegistrationLineage? l) {
    final start = l?.ageStartMinute;
    if (l == null || start == null) return null;
    return '${bytesToHex(l.current.bytes)}/$start/${l.currentMinute}/'
        '${l.first?.over18}';
  }

  /// Forgets reports and registrations this device no longer has. Asked at
  /// the edges: what a phone carried leaves its transit without an event, and
  /// only at the next access — [ModerationStore.objectOf] is one, the
  /// attested minute is not.
  void _forgetGone() {
    _reportMinute
        .removeWhere((hash, _) => store.objectOf(hexToBytes(hash)) == null);
    _lineageSeen.removeWhere((pseudonym, _) =>
        store.registrationLineageOf(hexToBytes(pseudonym))?.ageStartMinute ==
        null);
    _coverSeen
        .removeWhere((hash, _) => store.objectOf(hexToBytes(hash)) == null);
  }

  /// The attestations of [id] changed (met, or this holder attested it);
  /// [aged]: the minute its age counts from was set or moved earlier. An age
  /// gained is an event of the object's channel (§16.4 "The case": "Once the
  /// locally counted report tally reaches the threshold"). A registration
  /// may have its age now: it evaluates no channel.
  void attested(DurableId id, {bool aged = false}) {
    if (aged) _changes++;
    _returnChecked(bytesToHex(id.hash));
    final frame = store.objectOf(id.hash);
    // Let go at its first age: the hub saw no minute before nor after.
    if (frame == null) _changes++;
    final o = frame == null ? null : ModerationObject.parse(frame);
    if (o == null) return;
    if (o.kind == ModerationKind.registration) {
      final r = Registration.parse(o.body);
      if (r != null) {
        _registryChanged(r);
        _lineageAttested(r.pseudonym);
      }
      return;
    }
    if (o.kind == ModerationKind.report) _reportAttested(o);
    if (!store.isHeld(o.hash)) return;
    if (store.phone) _pullAgain(o);
    if (aged && _evaluatesAtAge(o)) _evaluate(ModerationTrigger.kept(o));
  }

  /// §16.4 "Pull instead of push": two witness keys other than its own
  /// release a drawn phone's request; they arrive after the object itself.
  void _pullAgain(ModerationObject o) {
    if (o.kind == ModerationKind.caseFile) {
      pull.caseHeld(o.bytes);
    } else if (o.kind == ModerationKind.csam &&
        csamTypeOf(o.body) == CsamObjectType.plausibilityCase) {
      pull.plausibilityCaseHeld(o.bytes);
    }
  }

  /// Whether [o] evaluates its channel when it gains its age: the objects of
  /// a procedure that runs. Not a report, a consumption object or an appeal
  /// — the bytes of what they form depend on the attestations this device
  /// holds of them — and not a directory entry, whose age no step reads.
  static bool _evaluatesAtAge(ModerationObject o) => switch (o.kind) {
        ModerationKind.vote ||
        ModerationKind.verdict ||
        ModerationKind.closure ||
        ModerationKind.objection ||
        ModerationKind.caseFile ||
        ModerationKind.caseHead =>
          true,
        ModerationKind.csam => switch (csamTypeOf(o.body)) {
            CsamObjectType.plausibilityCase ||
            CsamObjectType.plausibilityVerdict ||
            CsamObjectType.tempHide ||
            CsamObjectType.quorumProof =>
              true,
            _ => false,
          },
        _ => false,
      };

  /// [node] named [id] (`0x05`, `0x96`): a holder of a pulled case (§16.4),
  /// another namer of an own report (§16.4 "Reports").
  void named(DurableId id, String node) {
    pull.named(id, node);
    own.named(id.hash, node);
  }

  // ── A verdict against its case (§16.4 "A verdict on a phone", D-148) ──
  //
  // One path for both platforms: a phone checks "as a desktop does". Checked
  // once, kept with the object ([ModerationStore.markChecked]): the case
  // leaves after its retention, the verdict stays.

  /// On a phone: case identifier (16 B hex) → the held verdicts (frames)
  /// that name it and are not checked yet.
  final Map<String, Map<String, Uint8List>> _awaitingCase = {};
  final Set<String> _refused = {};

  /// Cases a phone fetched only to check a verdict, and checked: they go
  /// back once the attestations that follow the object on a fetch were met
  /// ([attested]), or at the next edge or opening.
  final Set<String> _returnAfterMeet = {};

  /// The case hash a held object must be checked against (§16.4 "A verdict
  /// on a phone": a verdict, a closure with proof — "it is
  /// checked as a verdict is" —, a plausibility verdict with votes — §16.6
  /// "checked — on a phone too"); `null` for an object that carries no
  /// proof to check (a closure of form 1, a "plausible" without votes: its
  /// age decides) or is none of these.
  static Uint8List? _caseToCheck(ModerationObject o) {
    switch (o.kind) {
      case ModerationKind.verdict:
        return Verdict.parse(o.body)?.caseHash;
      case ModerationKind.closure:
        final c = Closure.parse(o.body);
        return c != null && c.proven ? c.caseHash : null;
      case ModerationKind.csam:
        if (csamTypeOf(o.body) != CsamObjectType.plausibilityVerdict) {
          return null;
        }
        final v = PlausibilityVerdictObject.parse(o.body);
        return v != null && v.votes.isNotEmpty ? v.caseHash : null;
    }
    return null;
  }

  /// The procedure (hex of the case ID) a verdict, a closure or a
  /// plausibility verdict names; `''` for anything else.
  static String _procedureOf(ModerationObject o) {
    final id = switch (o.kind) {
      ModerationKind.verdict => Verdict.parse(o.body)?.caseId,
      ModerationKind.closure => Closure.parse(o.body)?.caseId,
      ModerationKind.csam
          when csamTypeOf(o.body) == CsamObjectType.plausibilityVerdict =>
        PlausibilityVerdictObject.parse(o.body)?.caseId,
      _ => null,
    };
    return id == null ? '' : bytesToHex(id);
  }

  /// The procedure (hex) a case or a plausibility case belongs to; `''` for
  /// anything else.
  String _procedureOfCase(ModerationObject o) {
    if (o.kind == ModerationKind.caseFile) {
      final c = CaseFile.parse(o.body);
      return c == null ? '' : bytesToHex(naming.caseId(c));
    }
    if (o.kind == ModerationKind.csam &&
        csamTypeOf(o.body) == CsamObjectType.plausibilityCase) {
      final c = PlausibilityCase.parse(o.body);
      return c == null ? '' : bytesToHex(c.roundZeroHash);
    }
    return '';
  }

  /// [o] (a verdict, a closure or a plausibility verdict) is held and not
  /// checked: checked now if its case is held; else a phone fetches the case
  /// and a desktop waits for it ([_caseForVerdicts]).
  void _verdictHeld(ModerationObject o) {
    final caseHash = _caseToCheck(o);
    if (caseHash == null || store.isChecked(o.hash)) return;
    final key = bytesToHex(o.hash);
    if (_refused.contains(key)) return;
    final held = store.objectOf(_id16(caseHash));
    if (!store.phone) {
      if (held != null && _settle(o, held)) return;
      // A held case of the same procedure with more rounds carries the
      // named one too.
      final procedure = _procedureOf(o);
      final kind = o.kind == ModerationKind.csam
          ? ModerationKind.csam
          : ModerationKind.caseFile;
      for (final c in store.heldOf(kind)) {
        if (_procedureOfCase(c) == procedure && _settle(o, c.bytes)) return;
      }
      return;
    }
    final caseKey = bytesToHex(_id16(caseHash));
    (_awaitingCase[caseKey] ??= {})[key] = o.bytes;
    if (held != null) {
      _checkAgainst(caseKey, held);
      _returnChecked(caseKey);
      return;
    }
    store.fetchForVerdict(caseHash);
    _log.debug('moderation: ${ModerationKind.name(o.kind)} '
        '${key.substring(0, 8)} — fetching its case ${caseKey.substring(0, 8)}');
  }

  /// Whether the case [frame] decided about [v]: checked for good, or
  /// rejected (§16.4 "A verdict the check refuses is rejected"). `false`:
  /// [frame] is not the case [v] names.
  bool _settle(ModerationObject v, Uint8List frame) {
    final r = _checkWith(v, frame);
    if (r.outcome == VerdictWithCase.caseMissing) return false;
    if (r.isValid) {
      store.markChecked(v.hash, facts: _factsFrom(v, frame));
      // A phone gives the case back; its reports stay spent (§16.4).
      if (store.phone && v.kind != ModerationKind.csam) {
        store.markSpent(
            CaseFile.parse(ModerationObject.parse(frame)!.body)!.reportHashes);
      }
    } else {
      final key = bytesToHex(v.hash);
      _refused.add(key);
      store.rejectHeld(v.hash, 'refused against its case: ${r.reason}');
      _log.warn('moderation: ${ModerationKind.name(v.kind)} '
          '${key.substring(0, 8)} refused against its case: ${r.reason}');
    }
    return true;
  }

  /// What the jury verdict [v] keeps of its case [frame]; `null` for a
  /// closure and a plausibility verdict. The start is learned when the case
  /// leaves: until then an earlier attestation may still move its age.
  static CheckedFacts? _factsFrom(ModerationObject v, Uint8List frame) {
    if (v.kind != ModerationKind.verdict) return null;
    final c = CaseFile.parse(ModerationObject.parse(frame)!.body)!;
    final o = ModerationObject.parse(c.channelEntry);
    final e = o == null ? null : DirectoryEntry.parse(o.body);
    return CheckedFacts(
        {for (final id in c.drawnRecordIds) bytesToHex(id)},
        {for (final x in c.evidence) bytesToHex(x)},
        {...c.reportHashes},
        null,
        [if (e != null) (minute: -1, text: entryTextKey(e))]);
  }

  /// [o] is about to leave the holdings ([ModerationStore.onLeaving]): with
  /// a case the start of its procedure would be lost, with a directory entry
  /// the text the badge compares.
  void _leaving(ModerationObject o) {
    _changes++;
    _coverSeen.remove(bytesToHex(o.hash));
    if (o.kind == ModerationKind.csam) {
      _quorumWaits.remove(bytesToHex(o.hash));
      return;
    }
    if (o.kind == ModerationKind.directoryEntry) {
      final e = DirectoryEntry.parse(o.body);
      final age = store.countedMinuteOf(o.hash);
      if (e != null && age != null) _keepText(e, age);
      return;
    }
    if (o.kind != ModerationKind.caseFile) return;
    final c = CaseFile.parse(o.body);
    if (c != null) {
      _learnStart(c.roundZeroHash, store.countedMinuteOf(c.roundZeroHash));
    }
  }

  /// The entry [e], aged [minute], leaves: a newer one took its place, and
  /// only the newest is held. Each badge verdict of its channel keeps the
  /// text if its probation needs it (§16.4 "Bad-badge probation": "a changed
  /// name or a changed description since the verdict") — of the entries up to
  /// the verdict the newest, of those after it the first with another text.
  /// So at most two beside the text of its case.
  void _keepText(DirectoryEntry e, int minute) {
    final text = entryTextKey(e);
    for (final o in store.heldOf(ModerationKind.verdict)) {
      final v = Verdict.parse(o.body), f = store.factsOf(o.hash);
      if (v == null ||
          f == null ||
          v.consequence != JuryConsequence.addBadBadge ||
          bytesToHex(v.channelId) != e.channelIdHex) {
        continue;
      }
      // Without an age yet the verdict counts as the younger of the two.
      final age = store.countedMinuteOf(o.hash) ?? minute;
      final fromCase = [for (final t in f.texts) if (t.minute < 0) t];
      final known = [
        for (final t in f.texts) if (t.minute >= 0) t,
        (minute: minute, text: text),
      ];
      ({int minute, String text})? before, after;
      for (final t in known) {
        if (t.minute <= age && (before == null || t.minute > before.minute)) {
          before = t;
        }
      }
      final reference = before?.text ?? fromCase.firstOrNull?.text;
      for (final t in known) {
        if (t.minute > age &&
            t.text != reference &&
            (after == null || t.minute < after.minute)) {
          after = t;
        }
      }
      final kept = [...fromCase, ?before, ?after];
      if (kept.length == f.texts.length && kept.every(f.texts.contains)) {
        continue;
      }
      f.texts
        ..clear()
        ..addAll(kept);
      store.saveFacts(o.hash);
    }
  }

  /// The procedure [caseId] counts from [minute]: kept with every checked
  /// verdict of it that has not learned a start yet.
  void _learnStart(Uint8List caseId, int? minute) {
    if (minute == null) return;
    final want = bytesToHex(caseId);
    for (final o in store.heldOf(ModerationKind.verdict)) {
      final f = store.factsOf(o.hash);
      if (f == null || f.caseStart != null || _procedureOf(o) != want) continue;
      f.caseStart = minute;
      store.saveFacts(o.hash);
    }
  }

  /// The case [caseKey] (16 B hex), fetched only to check a verdict, goes
  /// back to "not held" once checked (§16.0 "Not held").
  void _returnChecked(String caseKey) {
    if (!_returnAfterMeet.remove(caseKey)) return;
    final id = hexToBytes(caseKey);
    final frame = store.objectOf(id);
    final o = frame == null ? null : ModerationObject.parse(frame);
    final c = o == null || o.kind != ModerationKind.caseFile
        ? null
        : CaseFile.parse(o.body);
    // Round 0 only: the object of a later round does not carry the start.
    if (c != null && c.rounds.length == 1) {
      _learnStart(c.roundZeroHash, store.countedMinuteOf(o!.hash));
    }
    store.verdictChecked(id);
  }

  void _returnAllChecked() => _returnAfterMeet.toList().forEach(_returnChecked);

  /// [v] (a verdict, a closure with proof or a plausibility verdict) whole
  /// against [caseFrame] ([checkVerdictWithCase] and its siblings).
  VerdictWithCaseResult _checkWith(ModerationObject v, Uint8List caseFrame) =>
      switch (v.kind) {
        ModerationKind.closure => checkClosureWithCase(
            closureBody: v.body,
            fetchedCase: caseFrame,
            reading: reading,
            periods: periods),
        ModerationKind.csam => checkPlausibilityVerdictWithCase(
            verdictBody: v.body,
            fetchedCase: caseFrame,
            appealOf: _heldAppeal,
            appealedReportsOf: _appealedReports,
            periods: periods),
        _ => checkVerdictWithCase(
            verdictBody: v.body,
            fetchedCase: caseFrame,
            reading: reading,
            periods: periods),
      };

  /// The reports [appeal] is about, where this device holds them all.
  List<CarriedReport>? _appealedReports(CsamAppeal appeal) => appealedReports(
      appeal,
      [
        for (final o in store.heldOf(ModerationKind.csam))
          ?CsamQuorumObject.parse(o.body),
      ],
      csamReading);

  CsamAppeal? _heldAppeal(Uint8List appealHash) {
    final frame = store.objectOf(_id16(appealHash));
    final o = frame == null ? null : ModerationObject.parse(frame);
    if (o == null || o.kind != ModerationKind.csam) return null;
    final a = CsamAppeal.parse(o.body);
    return a != null && bytesToHex(a.hash) == bytesToHex(appealHash) ? a : null;
  }

  /// The case or plausibility case [o] is held: what waits for it is
  /// checked — on a phone what fetched it, on a desktop every unchecked
  /// object of its procedure.
  void _caseForVerdicts(ModerationObject o) {
    if (store.phone) {
      final caseKey = bytesToHex(o.hash);
      if (_awaitingCase.containsKey(caseKey)) _checkAgainst(caseKey, o.bytes);
      return;
    }
    final procedure = _procedureOfCase(o);
    if (procedure.isEmpty) return;
    for (final kind in o.kind == ModerationKind.csam
        ? const [ModerationKind.csam]
        : const [ModerationKind.verdict, ModerationKind.closure]) {
      for (final v in store.heldOf(kind)) {
        if (store.isChecked(v.hash) ||
            _procedureOf(v) != procedure ||
            _caseToCheck(v) == null) {
          continue;
        }
        _settle(v, o.bytes);
      }
    }
  }

  void _checkAgainst(String caseKey, Uint8List caseFrame) {
    final waiting = _awaitingCase[caseKey];
    if (waiting == null) return;
    for (final e in waiting.entries.toList()) {
      if (_settle(ModerationObject.parse(e.value)!, caseFrame)) {
        waiting.remove(e.key);
      }
    }
    if (waiting.isEmpty) {
      _awaitingCase.remove(caseKey);
      _returnAfterMeet.add(caseKey);
    }
  }

  /// Whether the held verdict [hash] (16 B identifier hash) — or a held
  /// closure or plausibility verdict — has its effect on this device: once
  /// checked whole against its case, on a phone and on a desktop ("Until it
  /// has checked it, the verdict has no effect", §16.4); an object without a
  /// proof to check (a closure of form 1, a "plausible" without votes) once
  /// held, its age decides.
  bool verdictEffective(Uint8List hash) {
    if (!store.isHeld(hash)) return false;
    if (store.isChecked(hash)) return true;
    final frame = store.objectOf(hash);
    final o = frame == null ? null : ModerationObject.parse(frame);
    if (o == null) return false;
    if (_caseToCheck(o) == null) return true; // its age decides
    // A phone asks for the case now ("the user opened the object", §16.0);
    // a desktop is checked at the arrival of either and once at the start.
    if (store.phone) _verdictHeld(o);
    return store.isChecked(hash);
  }

  // ── What the verdicts say (§16.4) ────────────────────────────────────

  /// The held verdict [hash] (SHA-256 or its 16 B identifier hash).
  Verdict? heldVerdict(Uint8List hash) {
    final frame = store.objectOf(_id16(hash));
    final o = frame == null ? null : ModerationObject.parse(frame);
    return o == null || o.kind != ModerationKind.verdict
        ? null
        : Verdict.parse(o.body);
  }

  /// The procedure of [v]: channel, category and report set — the same for
  /// two placements of its case (§16.4 "The case").
  static String _procedureKey(Verdict v, CheckedFacts f) =>
      '${bytesToHex(v.channelId)}|${v.category}|'
      '${(f.reports.toList()..sort()).join(',')}';

  /// Whether [a] stands for the procedure of both: the placement with the
  /// earlier `day`, then the smaller case ID ([CaseFile.holdsAgainst]);
  /// within one placement [verdictPrecedes].
  static bool _standsBefore(Verdict a, Verdict b) {
    if (a.day != b.day) return a.day < b.day;
    final byCase = compareBytes(a.caseId, b.caseId);
    return byCase != 0 ? byCase < 0 : verdictPrecedes(a, b);
  }

  /// The verdicts in effect here with what each keeps of its case, whether or
  /// not it has an age.
  List<(Verdict, CheckedFacts)> effectiveVerdicts() => [
        for (final o in store.heldOf(ModerationKind.verdict))
          if (verdictEffective(o.hash))
            if ((Verdict.parse(o.body), store.factsOf(o.hash))
                case (final v?, final f?))
              (v, f),
      ];

  /// The action verdicts in effect, one per procedure. The one reading every
  /// consequence is computed from, for the service and the procedure.
  List<ActionVerdict> actionVerdicts() {
    final standing = <String, (Verdict, CheckedFacts, int)>{};
    for (final o in store.heldOf(ModerationKind.verdict)) {
      final age = store.countedMinuteOf(o.hash);
      if (age == null || !verdictEffective(o.hash)) continue;
      final v = Verdict.parse(o.body), f = store.factsOf(o.hash);
      if (v == null || f == null) continue;
      final key = _procedureKey(v, f), prior = standing[key];
      if (prior == null || _standsBefore(v, prior.$1)) {
        standing[key] = (v, f, age);
      }
    }
    return [
      for (final (v, f, age) in standing.values)
        ActionVerdict(
            channelIdHex: bytesToHex(v.channelId),
            consequence: v.consequence,
            verdictHash: v.hash,
            ageMinute: age,
            caseStartMinute: f.caseStart ?? store.countedMinuteOf(v.caseId),
            drawnRecordIds: f.drawn,
            evidence: f.evidence),
    ];
  }

  /// The versions of the directory entries the badge compares, per channel
  /// (hex; §16.4 "Bad-badge probation"): the [held] entries with an age, what
  /// the badge verdicts kept of replaced ones ([_keepText]), and the text each
  /// verdict of [standing] ([actionVerdicts]) was formed on, placed at the
  /// start of its procedure — without a known start at the verdict's age.
  Map<String, List<EntryVersion>> entryVersions(List<ActionVerdict> standing,
      Iterable<(ModerationObject, DirectoryEntry)> held) {
    final out = <String, List<EntryVersion>>{};
    void add(String ch, int minute, String text) =>
        (out[ch] ??= []).add(EntryVersion.keyed(minute, text));
    for (final (o, e) in held) {
      final age = store.countedMinuteOf(o.hash);
      if (age != null) add(e.channelIdHex, age, entryTextKey(e));
    }
    for (final (v, f) in effectiveVerdicts()) {
      if (v.consequence != JuryConsequence.addBadBadge) continue;
      for (final t in f.texts) {
        if (t.minute >= 0) add(bytesToHex(v.channelId), t.minute, t.text);
      }
    }
    for (final s in standing) {
      if (s.consequence != JuryConsequence.addBadBadge) continue;
      for (final t in store.factsOf(s.verdictHash)?.texts ?? const []) {
        if (t.minute < 0) {
          add(s.channelIdHex, s.caseStartMinute ?? s.ageMinute, t.text);
        }
      }
    }
    return out;
  }

  /// The objections of channel [ch] that count, each against the verdict of
  /// [standing] ([actionVerdicts]) that stands for the procedure it names.
  /// One without an age counts from the minute this device accepted it, if
  /// that lies within the period (§16.4 "The objection"); its age, once
  /// known, decides.
  List<HeldObjection> objectionsOf(String ch, List<ActionVerdict> standing,
      Iterable<DirectoryEntry> entries, ConsequencePeriods periods) {
    final out = <HeldObjection>[];
    for (final o in store.heldOf(ModerationKind.objection)) {
      final x = Objection.parse(o.body);
      if (x == null || x.channelIdHex != ch) continue;
      final named = _id16(x.verdict);
      final v = heldVerdict(x.verdict);
      final first = store.countedMinuteOf(named);
      if (v == null || first == null || !verdictEffective(named)) continue;
      final facts = store.factsOf(named);
      if (facts == null) continue;
      var age = store.countedMinuteOf(o.hash);
      if (age == null) {
        final taken = store.acceptedMinuteOf(o.hash);
        if (taken == null) continue;
        age = taken < first ? first : taken;
      }
      if (!objectionTimely(
          firstVerdictAgeMinute: first,
          objectionAgeMinute: age,
          periods: periods)) {
        continue;
      }
      if (heldObjectionOf(x, ageMinute: age, entries: entries) == null) {
        continue;
      }
      final procedure = _procedureKey(v, facts);
      for (final s in standing) {
        if (s.channelIdHex != ch) continue;
        final sv = heldVerdict(s.verdictHash);
        final sf = store.factsOf(s.verdictHash);
        if (sv == null || sf == null || _procedureKey(sv, sf) != procedure) {
          continue;
        }
        out.add((
          verdictHash: s.verdictHash,
          ageMinute: compareBytes(s.verdictHash, x.verdict) == 0
              ? age
              : s.ageMinute,
        ));
      }
    }
    return out;
  }

  // ── Own objects ──────────────────────────────────────────────────────

  /// Hands an own report, consumption object or vote in for the cover
  /// stream (§16.5 "Feed-in" (1)). `false`: another kind (use [deposit]),
  /// too large, or the cover stream is not attached yet — the object then
  /// is not sent; the caller says so.
  bool feedIn(ModerationObject o) {
    if (!ModerationCover.fedIn(o.kind)) return false;
    final cover = ModerationCover.of(store);
    if (cover == null || !cover.feedIn(o)) return false;
    if (o.kind == ModerationKind.report) {
      own.follow(o, OwnWay.fedIn);
      _reportCreated(o);
    } else if (o.kind == ModerationKind.vote) {
      _voteCast(o);
    }
    return true;
  }

  /// Deposits an own object of a kind that is not fed in (§16.5
  /// "Feed-in" (1): registration, its renewal and change; directory entry,
  /// resolution object, objection, appeal,
  /// case and case head, verdict, closure, tombstone, temp-hide object,
  /// quorum proof): held here as own, then `0x90` at once and again at the
  /// edges until two holders acknowledged it. `false`: a kind that is fed
  /// in ([feedIn]), an object this device already holds from the network
  /// (it does not go out again), or one the own holdings refuse.
  /// [appendix]: the first generation an own renewal or change carries
  /// (§16.5); the holdings keep it and lend it to every `0x90`, fetch and
  /// cover packet of the object.
  bool deposit(ModerationObject o, {Uint8List? appendix}) {
    if (ModerationCover.fedIn(o.kind)) return false;
    final followed = own[o.hash];
    if (followed == null && store.isHeld(o.hash)) return false;
    final a = store.offer(o.bytes, own: true);
    if (!a.kept) {
      _log.warn('moderation: own ${ModerationKind.name(o.kind)} not kept: $a');
      return false;
    }
    if (appendix != null && o.kind == ModerationKind.registration) {
      store.appendixMet(o.id(), appendix);
    }
    _changes++;
    final f = own.follow(o, OwnWay.deposited);
    own.deposit(f, hub.transport, kChannelModeration);
    _ownCaseHeld(o);
    return true;
  }

  /// An own registration that went into the cover stream before
  /// registrations were deposited (D-212) and still has no age: followed as
  /// deposited from now on. `false`: nothing to move — another kind,
  /// followed already, not built here or no longer held, or aged.
  bool depositFedBefore(ModerationObject o) {
    if (o.kind != ModerationKind.registration || own[o.hash] != null) {
      return false;
    }
    if (!store.builtHere(o.hash) || store.attestedMinuteOf(o.hash) != null) {
      return false;
    }
    own.deposit(own.follow(o, OwnWay.deposited), hub.transport,
        kChannelModeration);
    return true;
  }

  /// A case or plausibility case built here is held now: it draws this
  /// device's own pseudonyms as one taken from the network does (§16.4
  /// "Pull instead of push", §16.6 "Selection and size"). Called once the
  /// object is followed and on its way: a failing listener must not keep
  /// the case from its holders. An own verdict, closure or case is checked
  /// here as one from the network is ([arrived] never sees it).
  void _ownCaseHeld(ModerationObject o) {
    _verdictHeld(o);
    _caseForVerdicts(o);
    try {
      if (o.kind == ModerationKind.caseFile) {
        pull.caseHeld(o.bytes);
      } else if (o.kind == ModerationKind.csam &&
          csamTypeOf(o.body) == CsamObjectType.plausibilityCase) {
        pull.plausibilityCaseHeld(o.bytes);
      }
    } catch (e, st) {
      _log.warn('moderation: request of own ${ModerationKind.name(o.kind)} '
          'not drawn: $e\n$st');
    }
  }

  // ── Edges (called by the hub) ────────────────────────────────────────

  /// An edge of §16.0 — start, network change, a new neighbour, a node that
  /// shows the moderation channel for the first time in the run: own reports
  /// not yet named by two other nodes are fed
  /// in again, own deposits not yet acknowledged twice deposited again; an
  /// own object this device no longer holds is forgotten.
  void edge() {
    _returnAllChecked();
    _forgetGone();
    _resend();
    _evaluate(const ModerationTrigger.edge());
  }

  /// The user opened the channel search, the requests tab or the report
  /// dialog.
  void opened() {
    _returnAllChecked();
    _forgetGone();
    _resend();
    _evaluate(const ModerationTrigger.opened());
  }

  void _resend() {
    final cover = ModerationCover.of(store);
    for (final o in own.all) {
      if (!store.isHeld(o.object.hash) && o.way == OwnWay.deposited) {
        own.forget(o.object.hash);
        continue;
      }
      switch (o.way) {
        case OwnWay.fedIn:
          cover?.feedIn(o.object);
        case OwnWay.deposited:
          own.deposit(o, hub.transport, kChannelModeration);
      }
    }
  }

  void _evaluate(ModerationTrigger t) {
    final e = evaluate;
    if (e == null) return;
    for (final o in e(t)) {
      deposit(o);
    }
  }

  // ── Event lines (§28.8) ──────────────────────────────────────────────

  void _reportCreated(ModerationObject o) {
    final r = ChannelReport.read(o.bytes);
    if (r == null) return;
    _log.info(moderationEventLine(ModerationEvent.reportCreated, {
      'report': bytesToHex(o.hash).substring(0, 16),
      'channel': bytesToHex(r.channelId).substring(0, 16),
      'category': r.category.name,
      'type': r.type.name,
    }));
  }

  void _voteCast(ModerationObject o) {
    final v = JuryVote.parse(o.body);
    if (v == null) return;
    _log.info(moderationEventLine(ModerationEvent.voteCast, {
      'case': bytesToHex(v.caseId).substring(0, 16),
      'round': v.juryRound,
    }));
  }

  static Uint8List _id16(Uint8List hash) => hash.length > kIdentifierHashBytes
      ? Uint8List.fromList(hash.sublist(0, kIdentifierHashBytes))
      : hash;

  static DurableId _durableId(Uint8List id16) =>
      DurableId(kChannelModeration, 0, 0, id16);
}
