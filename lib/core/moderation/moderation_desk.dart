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
///   * A VERDICT ON A PHONE — the case it names is fetched once
///     ([ModerationStore.fetchForVerdict]), the verdict checked whole against
///     it ([checkVerdictWithCase]) and the case put back ("not held") once
///     checked ([ModerationStore.verdictChecked]); until then the verdict has
///     no effect on that phone ([verdictEffective]).
///   * OWN OBJECTS — [feedIn] (registration, report, consumption object,
///     vote: whole in the cover stream) and [deposit] (every other kind:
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
    show CaseReading, attestedReportMinute, caseCheck;
import 'package:cleona/core/moderation/case_candidates.dart';
import 'package:cleona/core/moderation/case_file.dart'
    show CarriedReport, CaseFile;
import 'package:cleona/core/moderation/case_head.dart';
import 'package:cleona/core/moderation/channel_report.dart'
    show ChannelReport, reportCheck;
import 'package:cleona/core/moderation/channel_report_ledger.dart'
    show reportCaseReading;
import 'package:cleona/core/moderation/consequences.dart' show tombstoneCheck;
import 'package:cleona/core/moderation/csam_consumption.dart'
    show consumptionCheck;
import 'package:cleona/core/moderation/csam_objects.dart'
    show CsamAppeal, CsamObjectType, CsamReading, PlausibilityCase,
        PlausibilityVerdictObject, csamCheck, csamTypeOf;
import 'package:cleona/core/moderation/csam_procedure.dart'
    show checkPlausibilityVerdictWithCase, heldPlausibilityCaseLookup;
import 'package:cleona/core/moderation/directory_entry.dart';
import 'package:cleona/core/moderation/jury_vote.dart';
import 'package:cleona/core/moderation/juror_pull.dart';
import 'package:cleona/core/moderation/moderation_cover.dart';
import 'package:cleona/core/moderation/moderation_deposits.dart';
import 'package:cleona/core/moderation/moderation_events.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_procedure.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/moderation/objection.dart' show objectionCheck;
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

  /// The user opened the channel search or the requests tab (§16.0).
  opened,
}

/// One event for the procedure: its kind and, for [ModerationTriggerKind.kept],
/// the object.
class ModerationTrigger {
  final ModerationTriggerKind kind;
  final ModerationObject? object;

  const ModerationTrigger._(this.kind, this.object);
  const ModerationTrigger.edge() : this._(ModerationTriggerKind.edge, null);
  const ModerationTrigger.opened()
      : this._(ModerationTriggerKind.opened, null);
  const ModerationTrigger.kept(ModerationObject this.object)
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
        nowMinute: () => _nowMinute,
        profileDir: profileDir);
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
              reading: _csamReading,
              caseLookup: heldPlausibilityCaseLookup(
                  () => store.heldOf(ModerationKind.csam))))
      ..setCheck(ModerationKind.objection, objectionCheck())
      ..setCheck(ModerationKind.resolution, resolutionCheck())
      ..caseRoots = _caseRoots;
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
  late final CsamReading _csamReading = CsamReading(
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
      ageMinute: attestedReportMinute);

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

  // ── Arrivals (called by the hub's stock) ─────────────────────────────

  /// [frame] of the moderation channel is held or carried here now —
  /// fetched or deposited ([fromNode]: who handed it out), or taken from
  /// the cover stream.
  void arrived(Uint8List frame, {String? fromNode}) {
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
            default:
              break;
          }
        }
    }
    _evaluate(ModerationTrigger.kept(o));
  }

  /// The attestations of [id] changed (met, or this holder attested it): a
  /// registration may have its age now.
  void attested(DurableId id) {
    // An identifier without its kind byte (kindSize 0) is looked up.
    if (id.kindSize != 0 &&
        moderationKindOf(id.kindSize) != ModerationKind.registration) {
      return;
    }
    final frame = store.objectOf(id.hash);
    final o = frame == null ? null : ModerationObject.parse(frame);
    if (o == null || o.kind != ModerationKind.registration) return;
    final r = Registration.parse(o.body);
    if (r != null) _registryChanged(r);
  }

  /// [node] named [id] (`0x05`, `0x96`): a holder of a pulled case (§16.4),
  /// another namer of an own report (§16.4 "Reports").
  void named(DurableId id, String node) {
    pull.named(id, node);
    own.named(id.hash, node);
  }

  // ── A verdict on a phone (§16.4, D-148) ──────────────────────────────

  /// Case identifier (16 B hex) → the held verdicts (frames) that name it
  /// and are not checked yet.
  final Map<String, Map<String, Uint8List>> _awaitingCase = {};
  final Set<String> _checked = {};
  final Set<String> _refused = {};

  /// The case hash a held object must be checked against on a phone (§16.4
  /// "A verdict on a phone": a verdict, a closure with proof — "it is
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

  void _verdictHeld(ModerationObject o) {
    if (!store.phone) return;
    final caseHash = _caseToCheck(o);
    if (caseHash == null) return;
    final key = bytesToHex(o.hash);
    if (_checked.contains(key) || _refused.contains(key)) return;
    final caseKey = bytesToHex(_id16(caseHash));
    (_awaitingCase[caseKey] ??= {})[key] = o.bytes;
    final held = store.objectOf(_id16(caseHash));
    if (held != null) {
      _checkAgainst(caseKey, held);
      return;
    }
    store.fetchForVerdict(caseHash);
    _log.debug('moderation: ${ModerationKind.name(o.kind)} '
        '${key.substring(0, 8)} — fetching its case ${caseKey.substring(0, 8)}');
  }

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
            periods: periods),
        _ => checkVerdictWithCase(
            verdictBody: v.body,
            fetchedCase: caseFrame,
            reading: reading,
            periods: periods),
      };

  CsamAppeal? _heldAppeal(Uint8List appealHash) {
    final frame = store.objectOf(_id16(appealHash));
    final o = frame == null ? null : ModerationObject.parse(frame);
    if (o == null || o.kind != ModerationKind.csam) return null;
    final a = CsamAppeal.parse(o.body);
    return a != null && bytesToHex(a.hash) == bytesToHex(appealHash) ? a : null;
  }

  void _caseForVerdicts(ModerationObject o) {
    final caseKey = bytesToHex(o.hash);
    if (_awaitingCase.containsKey(caseKey)) _checkAgainst(caseKey, o.bytes);
  }

  void _checkAgainst(String caseKey, Uint8List caseFrame) {
    final waiting = _awaitingCase[caseKey];
    if (waiting == null) return;
    for (final e in waiting.entries.toList()) {
      final v = ModerationObject.parse(e.value)!;
      final r = _checkWith(v, caseFrame);
      if (r.outcome == VerdictWithCase.caseMissing) continue;
      waiting.remove(e.key);
      if (r.isValid) {
        _checked.add(e.key);
      } else {
        _refused.add(e.key);
        // §16.4 "A verdict the check refuses is rejected" — for good.
        store.rejectHeld(
            hexToBytes(e.key), 'refused against its case: ${r.reason}');
        _log.warn('moderation: ${ModerationKind.name(v.kind)} '
            '${e.key.substring(0, 8)} refused against its case: ${r.reason}');
      }
    }
    if (waiting.isEmpty) {
      _awaitingCase.remove(caseKey);
      store.verdictChecked(hexToBytes(caseKey));
    }
  }

  /// Whether the held verdict [hash] (16 B identifier hash) — or a held
  /// closure or plausibility verdict — has its effect on this device: on a
  /// desktop once held (its check ran with the case), on a phone once
  /// checked whole against its case; an object without a proof to check (a
  /// closure of form 1, a "plausible" without votes) once held, its age
  /// decides. A phone that has not checked it — after a start the memory
  /// is gone — fetches the case now: the user opened the object (§16.0
  /// "Not held").
  bool verdictEffective(Uint8List hash) {
    if (!store.isHeld(hash)) return false;
    if (!store.phone) return true;
    final key = bytesToHex(hash);
    if (_checked.contains(key)) return true;
    if (_refused.contains(key)) return false;
    final frame = store.objectOf(hash);
    final o = frame == null ? null : ModerationObject.parse(frame);
    if (o == null) return false;
    if (_caseToCheck(o) == null) return true;
    _verdictHeld(o);
    return _checked.contains(key);
  }

  // ── Own objects ──────────────────────────────────────────────────────

  /// Hands an own registration, report, consumption object or vote in for
  /// the cover stream (§16.5 "Feed-in" (1)). `false`: another kind (use
  /// [deposit]), too large, or the cover stream is not attached yet — the
  /// object then is not sent; the caller says so.
  /// [appendix]: the first generation an own renewal carries (§16.5), fed
  /// in with it.
  bool feedIn(ModerationObject o, {Uint8List? appendix}) {
    if (!ModerationCover.ridesWhole(o.kind)) return false;
    final cover = ModerationCover.of(store);
    if (cover == null || !cover.feedIn(o, appendix: appendix)) return false;
    if (o.kind == ModerationKind.report) {
      own.follow(o, OwnWay.fedIn);
      _reportCreated(o);
    } else if (o.kind == ModerationKind.vote) {
      _voteCast(o);
    }
    return true;
  }

  /// Deposits an own object of a kind that does not ride whole (§16.5
  /// "Feed-in" (1): directory entry, resolution object, objection, appeal,
  /// case and case head, verdict, closure, tombstone, temp-hide object,
  /// quorum proof): held here as own, then `0x90` at once and again at the
  /// edges until two holders acknowledged it. `false`: a kind that rides
  /// whole ([feedIn]), an object this device already holds from the network
  /// (it does not go out again), or one the own holdings refuse.
  bool deposit(ModerationObject o) {
    if (ModerationCover.ridesWhole(o.kind)) return false;
    final followed = own[o.hash];
    if (followed == null && store.isHeld(o.hash)) return false;
    final a = store.offer(o.bytes, own: true);
    if (!a.kept) {
      _log.warn('moderation: own ${ModerationKind.name(o.kind)} not kept: $a');
      return false;
    }
    final f = own.follow(o, OwnWay.deposited);
    own.deposit(f, hub.transport, kChannelModeration);
    return true;
  }

  // ── Edges (called by the hub) ────────────────────────────────────────

  /// An edge of §16.0: own reports not yet named by two other nodes are fed
  /// in again, own deposits not yet acknowledged twice deposited again; an
  /// own object this device no longer holds is forgotten.
  void edge() {
    _resend();
    _evaluate(const ModerationTrigger.edge());
  }

  /// The user opened the channel search or the requests tab.
  void opened() {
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
