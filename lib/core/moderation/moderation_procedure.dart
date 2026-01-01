/// The moderation procedure on this device (v4_2 §16.4 "The case", "Jury
/// selection", "Voting and replacement", "Verdict", "Canonical form",
/// "Consequence classes", "The objection"; §16.6). Plan S444 K4, step S5;
/// owner E-19 "Planen und direkt im Anschluß bauen", E-25 "a" (the forming
/// of cases is on — no switch).
///
/// It hangs itself on the desk's hook ([ModerationDesk.evaluate]) and is
/// asked at every event the desk sees: an object of the moderation channel
/// held here, an edge of §16.0, the user opening the search or the requests
/// tab. It answers with the objects that are due — the desk deposits them
/// (`0x90`, [ModerationDesk.deposit]):
///
///   * a CASE and its CASE HEAD once the locally counted report tally of a
///     channel and category reaches the threshold ([assembleCase]);
///   * a REPLACEMENT ROUND and its head once at least 5 seats are open
///     ([replacementRound]);
///   * the VERDICT once the approvals reach the quorum ([Verdict.assemble]);
///   * the CLOSURE "without result" at once with the NO votes that make the
///     quorum unreachable, or after the procedural deadline
///     ([Closure.place]);
///   * the TOMBSTONE once two independent procedures, or the first action
///     verdict and an objection period without a timely objection, hold
///     ([tombstoneBasis]);
///   * the CSAM objects (§16.6): temp-hide object and quorum proof once the
///     reporter quorums are reached, the plausibility case of a timely
///     appeal, its replacement rounds and verdict, and the stage-3
///     tombstone with its proof once the appeal window ended without a
///     successful appeal.
///
/// Every object is a function of what this device holds and of the minute of
/// the asking event, so two holders that hold the same build the same bytes
/// and the second deposit deduplicates (§16.4 "Canonical form"); what the
/// holdings already hold or have rejected is not built again.
///
/// ── WHO FORMS ─────────────────────────────────────────────────────────────
///
/// A desktop: it holds the moderation channel whole (§16.0 "Holders") — the
/// reports, the votes, the cases. A phone holds of the reports and votes only
/// its own; counted from its holdings every seat would look free and every
/// tally short, so a phone forms nothing (the norm: "Any holder that has the
/// votes may assemble", §16.4 "Canonical form"; "Any node that holds the
/// reports may assemble the temp-hide object", §16.6). It checks what others
/// formed ([ModerationDesk]).
///
/// ── NO CLOCK (CLAUDE.md rule 5) ───────────────────────────────────────────
///
/// No timer and no traffic of its own: a period that ran out is acted upon
/// at the next event (plan S444 §3 "Fristen ohne Uhr"). Ages are minutes
/// since 1970 UTC, in the live network the start of the UTC day (§16.0 "The
/// attestation").
///
/// ── THE BASIS OF A REPLACEMENT ROUND (where the norm is silent, E-13) ─────
///
/// The case format leaves `basis` of a round ≥ 1 to the seat block ("what
/// the case records about the votes and timeouts that freed the seats").
/// The norm makes the round checkable through "the draws of every round
/// recorded in the case object" and the ages of the votes (the seat ledger
/// recomputes at each round's start which seats were open,
/// `SeatState.roundMismatches`). The simplest choice that keeps two
/// assemblers bit-identical is a basis that records nothing beyond its own
/// format: one version byte ([kReplacementBasis]); a later format may add
/// content under another version.
library;

import 'dart:typed_data';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/moderation/case_assembly.dart';
import 'package:cleona/core/moderation/case_candidates.dart';
import 'package:cleona/core/moderation/case_file.dart';
import 'package:cleona/core/moderation/case_head.dart';
import 'package:cleona/core/moderation/channel_report.dart';
import 'package:cleona/core/moderation/channel_report_ledger.dart';
import 'package:cleona/core/moderation/consequences.dart';
import 'package:cleona/core/moderation/csam_consumption.dart'
    show CsamConsumption;
import 'package:cleona/core/moderation/csam_objects.dart';
import 'package:cleona/core/moderation/csam_procedure.dart';
import 'package:cleona/core/moderation/directory_entry.dart';
import 'package:cleona/core/moderation/jury_vote.dart' show JuryVote;
import 'package:cleona/core/moderation/moderation_config.dart'
    show CaseRules, JuryConsequence, ReportCategory;
import 'package:cleona/core/moderation/moderation_desk.dart';
import 'package:cleona/core/moderation/moderation_events.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/moderation/objection.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/moderation/resolution.dart';
import 'package:cleona/core/moderation/seat_ledger.dart';
import 'package:cleona/core/moderation/verdict.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;
import 'package:mycelium/durable_id.dart' show kIdentifierHashBytes;

/// The basis of a replacement round this device draws (format version 1,
/// nothing else; see the library comment).
Uint8List get kReplacementBasis => Uint8List.fromList(const [1]);

class ModerationProcedure {
  final ModerationDesk desk;
  final DateTime Function() _now;
  final CLogger _log;
  final JuryPeriods juryPeriods;
  final ConsequencePeriods consequencePeriods;
  final CsamPeriods csamPeriods;
  final ReportRules rules;

  /// Every event line this procedure writes (§28.8), besides the log — for
  /// a test that reads the chain.
  void Function(String line)? onEvent;

  /// The operator's key on this device for a channel (an appeal, §16.6) —
  /// set by the service (building block K5); `null`: none here.
  CsamAppealSigner? Function(Uint8List channelId) appealSigner = (_) => null;

  /// The CSAM procedure over this device's holdings — what the service asks
  /// for the state of a channel and to file an appeal (`csamDesk`, K5).
  late final HeldCsamDesk csam = HeldCsamDesk(
    held: _heldCsam,
    votesOf: _agedVotesOf,
    reading: desk.csamReading,
    authorized: _mayAppeal,
    signerOf: (ch) => appealSigner(ch),
    deposit: (o) => desk.deposit(o),
    log: _event,
    isChecked: store.isChecked,
    seen: store.quorumSeen,
    markSeen: store.markQuorumSeen,
    languageOf: desk.channelLanguage,
    periods: csamPeriods,
    juryPeriods: juryPeriods,
  );

  static final Expando<ModerationProcedure> _ofDesk =
      Expando('moderation-procedure');

  /// The procedure of [desk], once attached.
  static ModerationProcedure? of(ModerationDesk desk) => _ofDesk[desk];

  /// Builds the procedure of [desk] once and sets the desk's hook.
  static ModerationProcedure attach(ModerationDesk desk,
      {DateTime Function()? clock,
      String? profileDir,
      JuryPeriods? juryPeriods,
      ConsequencePeriods? consequencePeriods,
      CsamPeriods? csamPeriods,
      ReportRules? rules}) {
    final held = _ofDesk[desk];
    if (held != null) return held;
    final p = ModerationProcedure._(desk,
        clock ?? DateTime.now,
        CLogger.get('moderation', profileDir: profileDir),
        juryPeriods ?? JuryPeriods.active,
        consequencePeriods ?? ConsequencePeriods.active,
        csamPeriods ?? CsamPeriods.active,
        rules ?? ReportRules.active);
    _ofDesk[desk] = p;
    // A hook set before (the service's edge hook, K5 P39-2) keeps being
    // called: chained, never replaced. The service chains the same way.
    final prior = desk.evaluate;
    desk.evaluate = prior == null
        ? p.evaluate
        : (t) => [...prior(t), ...p.evaluate(t)];
    return p;
  }

  ModerationProcedure._(this.desk, this._now, this._log, this.juryPeriods,
      this.consequencePeriods, this.csamPeriods, this.rules);

  ModerationStore get store => desk.store;

  int get _nowMinute => csamEventMinute(_now(), ages: desk.ages);

  // ── The hook ──────────────────────────────────────────────────────────

  /// How many channels [evaluate] went through — read by the smokes.
  int evaluations = 0;

  /// Channel (hex) → what its last evaluation read: the desk's count of
  /// changes ([ModerationDesk.changes]) and the minute. The procedure reads
  /// no other clock, so a repeat at the same mark finds the same. Taken
  /// before the evaluation: what that changes itself counts for the next.
  /// Only channels this device holds something of; cut to them at the edges.
  final Map<String, (int, int)> _evaluated = {};

  /// How many channels [_evaluated] remembers — read by the smokes.
  int get channelsKept => _evaluated.length;

  /// What is due after [t]: at an arrival for the channel of the object
  /// that arrived, at an edge or an opening for every channel this device
  /// holds something of. A repeat from the cover stream
  /// ([ModerationTrigger.again]) is asked only when something may have
  /// changed since the channel's last evaluation. A phone forms nothing
  /// (library comment).
  List<ModerationObject> evaluate(ModerationTrigger t) {
    if (store.phone) return const [];
    final s = _Snapshot(this);
    final mark = (desk.changes, _nowMinute);
    final Iterable<String> channels;
    if (t.kind == ModerationTriggerKind.kept) {
      final o = t.object;
      if (o == null || o.kind == ModerationKind.registration) return const [];
      final ch = s.channelOf(o);
      if (ch == null) return const [];
      if (t.again && _evaluated[ch] == mark) return const [];
      channels = [ch];
    } else {
      channels = s.channels;
      _evaluated.clear();
    }
    final out = <ModerationObject>[];
    for (final ch in channels) {
      _evaluated[ch] = mark;
      evaluations++;
      try {
        _channel(ch, s, out);
      } catch (e, st) {
        _log.warn('moderation: procedure of channel ${ch.substring(0, 8)} '
            'failed: $e\n$st');
      }
    }
    return out;
  }

  void _channel(String ch, _Snapshot s, List<ModerationObject> out) {
    for (final cat in ReportCategory.values) {
      if (cat == ReportCategory.illegalCSAM) continue;
      _standard(ch, cat, s, out);
    }
    _tombstone(ch, s, out);
    _csam(ch, s, out);
  }

  // ── Helpers ───────────────────────────────────────────────────────────

  /// The age of a held object by its identifier hash (16 B), as the
  /// procedure counts it.
  int? _age16(Uint8List id16) {
    final m = store.attestedMinuteOf(_id16(id16));
    if (m == null) return null;
    return desk.ages.ageInMinutes
        ? m
        : m ~/ Duration.minutesPerDay * Duration.minutesPerDay;
  }

  /// [o] goes out unless the holdings already hold or rejected it or it is
  /// in [out] already. Whether it was added.
  bool _emit(List<ModerationObject> out, ModerationObject o) {
    if (store.isHeld(o.hash) || store.isRejected(o.hash)) return false;
    final hex = bytesToHex(o.hash);
    if (out.any((x) => bytesToHex(x.hash) == hex)) return false;
    out.add(o);
    return true;
  }

  void _event(String line) {
    _log.info(line);
    onEvent?.call(line);
  }

  static Uint8List _id16(Uint8List hash) => hash.length > kIdentifierHashBytes
      ? Uint8List.fromList(hash.sublist(0, kIdentifierHashBytes))
      : hash;

  static String _h16(Uint8List b) => bytesToHex(b).substring(0, 16);

  CarriedReport _carried(ModerationObject o) => CarriedReport(o.bytes, [
        for (final a in store.attestationsOf(o.id())) a.bytes,
      ]);

  // ── The registry view ─────────────────────────────────────────────────

  /// The registrations of [language] as the case reads them: the jury
  /// candidates by their minutes (owner E-22, as [ModerationDesk.candidates]),
  /// and those that name the language without the jury flags, so that
  /// "Registrierungen_Sprache" counts them too.
  List<CandidateRegistration> _registrationsOf(String language, _Snapshot s) {
    final lang = language.toLowerCase();
    final out = <CandidateRegistration>[];
    for (final l in s.lineages) {
      final m = l.candidateMinutes(lang);
      if (m != null) {
        out.add(CandidateRegistration(l.current, m.since, m.renewedAt));
        continue;
      }
      if (l.current.qualifiesAsJurorByFlags) continue;
      final since = l.languageSinceMinute(lang);
      if (since == null) continue;
      final renewed = l.renewedAtMinute ?? since;
      out.add(CandidateRegistration(
          l.current, since, renewed < since ? since : renewed));
    }
    return out;
  }

  int _registrationCount(String language, _Snapshot s) {
    final lang = language.toLowerCase();
    return s.lineages.where((l) => l.current.languages.contains(lang)).length;
  }

  /// The ledger over the reports of everyone who reported on [ch] (their
  /// reports on other channels count for the rate, §16.4 table) and every
  /// consumption object (the bond, §16.6).
  ReportLedger _ledger(String ch, _Snapshot s) {
    final reporters = {
      for (final (_, r) in s.reports)
        if (r.channelIdHex == ch) bytesToHex(r.pseudonym),
    };
    return ReportLedger.of(
      reports: [
        for (final (o, r) in s.reports)
          if (reporters.contains(bytesToHex(r.pseudonym))) _carried(o),
      ],
      consumptions: [for (final o in s.consumptions) _carried(o)],
      registry: desk.reporterRegistration,
      nowMinute: _nowMinute,
      resolved: resolvedBy(
          resolutions: s.resolutions,
          reportOf: (h) => store.objectOf(_id16(h)),
          entries: [for (final e in s.entries.values) e.$2]),
      rules: rules,
      ages: desk.ages,
    );
  }

  // ── The standard procedure (§16.4) ────────────────────────────────────

  /// The case of procedure [latest] (its latest round) with its view: the
  /// age of the case for round 0, of the case head of each later round
  /// (§16.4 "Every period … counts from the age"). `null` while an age is
  /// not attested yet.
  HeldCase? _held(CaseFile latest, _Snapshot s) {
    final start = _age16(latest.roundZeroHash);
    if (start == null) return null;
    final starts = <int>[start];
    for (var r = 1; r < latest.rounds.length; r++) {
      final want = bytesToHex(latest.hashOfRound(r));
      int? m;
      for (final (o, h) in s.heads) {
        if (bytesToHex(h.caseHash) == want) m = _age16(o.hash);
      }
      if (m == null) return null;
      starts.add(m);
    }
    try {
      return (
        file: latest,
        ref: caseRefOf(latest,
            caseStartMinute: start,
            roundStartMinutes: starts,
            naming: desk.naming),
      );
    } on ArgumentError {
      return null;
    }
  }

  /// The result of [held] by the verdicts and closures held (§16.4
  /// "Precedence").
  CaseResult _result(HeldCase held, _Snapshot s) {
    final id = bytesToHex(held.ref.caseId);
    return caseResult(
      caseId: held.ref.caseId,
      verdicts: [
        for (final (_, v) in s.verdicts)
          if (bytesToHex(v.caseId) == id &&
              v.highestRound < held.file.rounds.length &&
              v.verify(held) == VerdictCheck.valid)
            v,
      ],
      closures: [
        for (final (o, c) in s.closures)
          if (bytesToHex(c.caseId) == id)
            if (_age16(o.hash) case final age?) (closure: c, ageMinute: age),
      ],
      caseStartMinute: held.ref.caseStartMinute,
      periods: juryPeriods,
      held: held,
    );
  }

  void _standard(String ch, ReportCategory cat, _Snapshot s,
      List<ModerationObject> out) {
    final latest = <String, CaseFile>{};
    for (final (_, c) in s.cases) {
      if (bytesToHex(c.channelId) != ch || c.category != cat.index) continue;
      final key = bytesToHex(c.roundZeroHash);
      final prior = latest[key];
      if (prior == null || c.rounds.length > prior.rounds.length) {
        latest[key] = c;
      }
    }
    // §16.4 "The case": of two placements of one procedure the other "is not
    // drawn for" — also once the one that holds is closed. It is neither
    // driven nor does it keep new reports from forming a case.
    bool yields(CaseFile c) => latest.values
        .any((x) => x.sameProcedureAs(c) && !c.holdsAgainst(x));
    // A placement that arrives after its closed procedure has left.
    final gone = store.spentReports;
    bool dead(CaseFile c) => c.reportHashes.every(gone.contains);
    final open = <HeldCase?>[];
    // §16.4: "a report carried in a closed case is spent and does not count
    // again" — also once the case has left.
    final spent = {
      ...gone,
      for (final (v, f) in s.effective)
        if (bytesToHex(v.channelId) == ch) ...f.reports,
    };
    for (final c in latest.values) {
      final held = _held(c, s);
      if (held != null && _result(held, s).closed) {
        spent.addAll(c.reportHashes);
      } else if (!yields(c) && !dead(c)) {
        open.add(held);
      }
    }
    if (open.isNotEmpty) {
      for (final held in open) {
        if (held != null) _seats(held, s, out);
      }
      return;
    }
    _form(ch, cat, spent, s, out);
  }

  void _seats(HeldCase held, _Snapshot s, List<ModerationObject> out) {
    final st = evaluateSeats(
        c: held.ref,
        votes: _agedVotesOf(held.ref.caseId),
        atMinute: _nowMinute,
        periods: juryPeriods);
    final c = held.file;
    switch (st.outcome) {
      case CaseOutcome.approved:
        final v = Verdict.assemble(held: held, seats: st);
        if (v != null && _emit(out, v.object)) {
          _event(moderationEventLine(ModerationEvent.verdictClosed, {
            'case': _h16(held.ref.caseId),
            'channel': _h16(c.channelId),
            'result': 'action',
            'consequence': v.consequence.name,
          }));
        }
      case CaseOutcome.replacementDue:
        final CaseFile next;
        try {
          next = replacementRound(c,
              openSeats: st.openSeats,
              candidates: desk.candidates(c.language, c.day),
              basis: kReplacementBasis);
        } on StateError catch (e) {
          _log.debug('moderation: no replacement round for '
              '${_h16(held.ref.caseId)}: ${e.message}');
          return;
        } on ArgumentError catch (e) {
          _log.debug('moderation: no replacement round for '
              '${_h16(held.ref.caseId)}: ${e.message}');
          return;
        }
        if (_emit(out, next.object)) {
          _emit(out, CaseHead.of(next).object);
          _caseFormed(next, held.ref.caseId);
        }
      case CaseOutcome.exhausted || CaseOutcome.deadlineExpired:
        final closure = Closure.place(held: held, seats: st);
        if (closure != null && _emit(out, closure.object)) {
          _event(moderationEventLine(ModerationEvent.verdictClosed, {
            'case': _h16(held.ref.caseId),
            'channel': _h16(c.channelId),
            'result': 'no-result',
            'form': closure.proven ? 2 : 1,
          }));
        }
      case CaseOutcome.running:
        break;
    }
  }

  void _caseFormed(CaseFile c, Uint8List caseId) =>
      _event(moderationEventLine(ModerationEvent.caseFormed, {
        'case': _h16(caseId),
        'channel': _h16(c.channelId),
        'category': ReportCategory.values[c.category].name,
        'round': c.juryRound,
        'jurySize': c.jurySize,
        'day': c.day,
      }));

  /// Forms the case of [ch] and [cat] once the tally reaches the threshold
  /// (§16.4 "The case"), from the reports not spent by a closed case.
  void _form(String ch, ReportCategory cat, Set<String> spent, _Snapshot s,
      List<ModerationObject> out) {
    final entry = s.entries[ch];
    if (entry == null) return; // the language follows from the entry (§16.6)
    // A cheap bound before any signature is checked: one report per
    // pseudonym counts, and the threshold is at least the halved floor.
    final pseudonyms = {
      for (final (_, r) in s.reports)
        if (r.channelIdHex == ch && r.category == cat) bytesToHex(r.pseudonym),
    };
    if (pseudonyms.length < CaseRules.carriedReportsAtLeast) return;
    final language = entry.$2.language;
    final regs = _registrationsOf(language, s);
    final ledger = _ledger(ch, s);
    final channelId = entry.$2.channelId;
    final reports = [
      for (final (o, r) in s.reports)
        if (r.channelIdHex == ch && r.category == cat) _carried(o),
    ];
    final earlier = <String, CaseFile>{};
    for (final (_, c) in s.cases) {
      if (bytesToHex(c.channelId) != ch) continue;
      final key = bytesToHex(c.roundZeroHash);
      final prior = earlier[key];
      if (prior == null || c.rounds.length > prior.rounds.length) {
        earlier[key] = c;
      }
    }
    CaseAssembly assemble(bool halved) => assembleCase(
          channelId: channelId,
          category: cat,
          language: language,
          channelEntry: entry.$1.bytes,
          reports: reports,
          reading: ledger.caseReading(rules: rules, ages: desk.ages),
          registrations: regs,
          spentReports: spent,
          earlierCases: earlier.values,
          earlierVerdicts: [
            for (final (v, f) in s.effective)
              if (bytesToHex(v.channelId) == ch)
                (caseId: v.caseId, drawn: f.drawn),
          ],
          continuesTombstoned: halved,
          periods: desk.periods,
          ages: desk.ages,
        );
    var a = assemble(false);
    // §16.4 "Limit of enforcement" (2): the halved threshold holds only if
    // the case it forms shares an evidence post with a tombstone's cases.
    if (a.caseFile == null && a.pending == 'below the threshold') {
      final view = s.consequences;
      final halved = assemble(true);
      final c = halved.caseFile;
      if (c != null && view.continuesTombstonedAt(c.evidence, _nowMinute)) {
        a = halved;
      }
    }
    final c = a.caseFile;
    if (c == null) return;
    if (_emit(out, c.object)) {
      _emit(out, CaseHead.of(c).object);
      _caseFormed(c, c.roundZeroHash);
    }
  }

  // ── The tombstone (§16.4 "Consequence classes", "The objection") ──────

  void _tombstone(String ch, _Snapshot s, List<ModerationObject> out) {
    if (s.tombstones.any((t) => t.$2.channelIdHex == ch)) return;
    final verdicts = [
      for (final v in s.actionVerdicts)
        if (v.channelIdHex == ch) v,
    ];
    if (!verdicts.any((v) => v.consequence == JuryConsequence.deleteChannel)) {
      return;
    }
    final entry = s.entries[ch];
    final basis = tombstoneBasis(
        verdicts: verdicts,
        channelIdHex: ch,
        objections: desk.objectionsOf(ch, verdicts,
            [if (entry != null) entry.$2], consequencePeriods),
        atMinute: _nowMinute,
        periods: consequencePeriods);
    if (basis == null) return;
    final first = desk.heldVerdict(basis.first.verdictHash);
    if (first == null) return;
    final t = Tombstone.of(basis, language: first.language);
    if (_emit(out, t.object)) {
      _event(moderationEventLine('tombstone-placed', {
        'channel': ch.substring(0, 16),
        'path': basis.second == null ? 'objection-period' : 'second-procedure',
      }));
    }
  }

  // ── The CSAM special procedure (§16.6) ────────────────────────────────

  Iterable<Aged<ModerationObject>> _heldCsam() sync* {
    for (final o in store.heldOf(ModerationKind.csam)) {
      final age = _age16(o.hash);
      if (age != null) yield Aged(o, age);
    }
  }

  List<HeldVote> _agedVotesOf(Uint8List caseId) {
    final want = bytesToHex(caseId);
    return [
      for (final o in store.heldOf(ModerationKind.vote))
        if (JuryVote.parse(o.body) case final v?)
          if (bytesToHex(v.caseId) == want)
            if (_age16(o.hash) case final age?) HeldVote(v, age),
    ];
  }

  /// The channel key, or the owner or an admin of the held directory entry
  /// (§16.6 "Right of appeal").
  bool _mayAppeal(Uint8List channelId, Uint8List signer) {
    final ch = bytesToHex(channelId);
    if (bytesToHex(directoryChannelIdOf(signer)) == ch) return true;
    final e = _Snapshot(this).entries[ch]?.$2;
    if (e == null) return false;
    final hex = bytesToHex(signer);
    return bytesToHex(e.owner) == hex ||
        e.admins.any((a) => bytesToHex(a) == hex);
  }

  void _csam(String ch, _Snapshot s, List<ModerationObject> out) {
    final quorum = [
      for (final (_, q) in s.csamQuorum)
        if (bytesToHex(q.channelId) == ch) q,
    ];
    final hasReports = s.reports.any((x) =>
        x.$2.channelIdHex == ch && x.$2.category == ReportCategory.illegalCSAM);
    if (quorum.isEmpty && !hasReports) return;
    final entry = s.entries[ch];
    final channelId = entry?.$2.channelId ??
        (quorum.isEmpty ? null : quorum.first.channelId);
    if (channelId == null) return;
    final now = _nowMinute;
    final state = csam.stateOf(channelId, now);
    final language = entry?.$2.language ?? quorum.first.language;

    // Stage 2 and stage 3: the quorum objects, from the counted reports.
    // Only an object that stands keeps this device from forming its own; one
    // it built itself always does, so a changed order never forms a second.
    // [state] has checked every object with an age; the rest is checked here.
    bool stands(CsamQuorumObject q) =>
        (entry == null || q.language == entry.$2.language) &&
        (store.quorumSeen(q.hash) ||
            store.builtHere(q.hash) ||
            (!state.notValid.contains(bytesToHex(q.hash)) &&
                checkCsamQuorumObject(q, reading: csam.reading).valid));
    bool has(CsamObjectType t) => quorum.any((q) => q.type == t && stands(q));
    final type = state.stage == CsamStage.none && !has(CsamObjectType.tempHide)
        ? CsamObjectType.tempHide
        : state.stage == CsamStage.tempHidden &&
                !has(CsamObjectType.quorumProof)
            ? CsamObjectType.quorumProof
            : null;
    if (type != null && entry != null) {
      final a = assembleCsamQuorumObject(
          type: type,
          channelId: channelId,
          language: language,
          counted: _ledger(ch, s).countedFor(channelId, ReportCategory.illegalCSAM),
          registrations: _registrationCount(language, s));
      final o = a.object;
      if (o != null && _emit(out, o.object)) {
        _event(csamEventLine(
            type == CsamObjectType.tempHide
                ? 'temp-hide-placed'
                : 'quorum-proof-placed',
            channelId,
            {'object': _h16(o.hash), 'reports': o.reportHashes.length}));
      }
    }

    // The plausibility jury of every timely appeal (§16.6 "Admin appeal").
    for (final x in state.appeals) {
      _plausibility(ch, x.appeal, quorum, entry, s, out);
    }

    // Stage 3 took effect: the tombstone, accompanied by the proof.
    final proof = state.quorumProof;
    if (state.stage == CsamStage.tombstoneDue &&
        proof != null &&
        !s.tombstones.any((t) => t.$2.channelIdHex == ch)) {
      final t = Tombstone.csam(
          channelId: channelId, language: proof.language, proofHash: proof.hash);
      if (_emit(out, t.object)) {
        _event(csamEventLine('tombstone-placed', channelId,
            {'proof': _h16(proof.hash)}));
      }
    }
  }

  void _plausibility(String ch, CsamAppeal appeal, List<CsamQuorumObject> quorum,
      (ModerationObject, DirectoryEntry)? entry, _Snapshot s,
      List<ModerationObject> out) {
    final counts = csam.countsFor(appeal, quorum);
    final latest = <String, PlausibilityCase>{};
    for (final (_, c) in s.plausibilityCases) {
      if (!counts(c)) continue;
      final key = bytesToHex(c.roundZeroHash);
      final prior = latest[key];
      if (prior == null || c.rounds.length > prior.rounds.length) {
        latest[key] = c;
      }
    }
    if (latest.isEmpty) {
      // Decided already: the case left after its retention.
      final appealHex = bytesToHex(appeal.hash);
      final held = [for (final (_, c) in s.plausibilityCases) c];
      if (s.plausibilityVerdicts.any((v) =>
          bytesToHex(v.$2.appeal) == appealHex && csam.settled(v.$2, held))) {
        return;
      }
      _plausibilityCase(ch, appeal, quorum, entry, s, out);
      return;
    }
    for (final c in latest.values) {
      final zero = bytesToHex(c.roundZeroHash);
      if (s.plausibilityVerdicts.any((v) => bytesToHex(v.$2.caseId) == zero)) {
        continue;
      }
      final starts = plausibilityRoundStarts(c, (h) => _age16(_id16(h)));
      if (starts == null) continue;
      final ref = plausibilityCaseRef(c,
          caseStartMinute: starts.first, roundStartMinutes: starts);
      final st = evaluateSeats(
          c: ref,
          votes: _agedVotesOf(ref.caseId),
          atMinute: _nowMinute,
          periods: juryPeriods);
      if (st.outcome == CaseOutcome.replacementDue) {
        final PlausibilityCase next;
        try {
          next = plausibilityReplacementRound(c,
              openSeats: st.openSeats,
              candidates: desk.candidates(c.language, c.day),
              basis: kReplacementBasis);
        } on StateError {
          continue;
        } on ArgumentError {
          continue;
        }
        if (_emit(out, next.object)) {
          _event(csamEventLine('plausibility-case-formed', c.channelId,
              {'case': _h16(c.roundZeroHash), 'round': next.juryRound}));
        }
        continue;
      }
      final v = PlausibilityVerdictObject.assemble(c: c, ref: ref, seats: st);
      if (v != null && _emit(out, v.object)) {
        _event(csamEventLine('plausibility-verdict', c.channelId, {
          'case': _h16(c.roundZeroHash),
          'result': v.fabricated ? 'fabricated' : 'plausible',
          'votes': v.votes.length,
        }));
      }
    }
  }

  /// The case of the content-blind plausibility jury of [appeal] (§16.6),
  /// drawn from the appeal's selection period.
  void _plausibilityCase(String ch, CsamAppeal appeal,
      List<CsamQuorumObject> quorum,
      (ModerationObject, DirectoryEntry)? entry, _Snapshot s,
      List<ModerationObject> out) {
    if (entry == null) return;
    final appealMinute = _age16(_id16(appeal.hash));
    if (appealMinute == null) return;
    // The appeal is timely only against an object that counts here; what
    // changed since — a registration, the order of the reports — does not
    // take the jury from the operator.
    final reports = appealedReports(appeal, quorum, csam.reading);
    if (reports == null) return;
    // A case that does not count for the held appeal it names blocks nobody.
    final countsBy = {
      for (final (_, a) in s.appeals)
        bytesToHex(a.hash): csam.countsFor(a, quorum),
    };
    final excluded = <String>{
      for (final (_, c) in s.plausibilityCases)
        if (bytesToHex(c.channelId) == ch &&
            (countsBy[bytesToHex(c.appeal)]?.call(c) ?? true))
          for (final id in c.drawnRecordIds) bytesToHex(id),
    };
    final c = assemblePlausibilityCase(
        appeal: appeal,
        appealMinute: appealMinute,
        targetReports: reports,
        channelEntry: entry.$1.bytes,
        registrations: _registrationsOf(appeal.language, s),
        excludedHex: excluded,
        periods: desk.periods,
        ages: desk.ages);
    if (c != null && _emit(out, c.object)) {
      _event(csamEventLine('plausibility-case-formed', c.channelId, {
        'case': _h16(c.roundZeroHash),
        'round': 0,
        'jurySize': c.jurySize,
      }));
    }
  }
}

extension on ChannelReport {
  String get channelIdHex => bytesToHex(channelId);
}

/// What this device holds, read once per asking event.
class _Snapshot {
  final ModerationProcedure p;
  _Snapshot(this.p);

  ModerationStore get _store => p.store;

  List<(ModerationObject, T)> _of<T extends Object>(
          int kind, T? Function(Uint8List body) parse) =>
      [
        for (final o in _store.heldOf(kind))
          if (parse(o.body) case final x?) (o, x),
      ];

  late final List<RegistrationLineage> lineages = [
    for (final o in _store.heldOf(ModerationKind.registration))
      if (Registration.parse(o.body) case final r?)
        ?_store.registrationLineageOf(r.pseudonym),
  ];

  late final List<(ModerationObject, ChannelReport)> reports = [
    for (final o in _store.heldOf(ModerationKind.report))
      if (ChannelReport.read(o.bytes) case final r?) (o, r),
  ];

  late final List<ModerationObject> consumptions =
      _store.heldOf(ModerationKind.consumption);

  late final List<Resolution> resolutions = [
    for (final o in _store.heldOf(ModerationKind.resolution))
      ?Resolution.parse(o.body),
  ];

  late final List<(ModerationObject, CaseFile)> cases =
      _of(ModerationKind.caseFile, CaseFile.parse);
  late final List<(ModerationObject, CaseHead)> heads =
      _of(ModerationKind.caseHead, CaseHead.parse);
  late final List<(ModerationObject, Verdict)> verdicts =
      _of(ModerationKind.verdict, Verdict.parse);
  late final List<(ModerationObject, Closure)> closures =
      _of(ModerationKind.closure, Closure.parse);
  late final List<(ModerationObject, Objection)> objections =
      _of(ModerationKind.objection, Objection.parse);
  late final List<(ModerationObject, Tombstone)> tombstones =
      _of(ModerationKind.tombstone, Tombstone.parse);

  late final List<(ModerationObject, CsamQuorumObject)> csamQuorum =
      _of(ModerationKind.csam, CsamQuorumObject.parse);
  late final List<(ModerationObject, PlausibilityCase)> plausibilityCases =
      _of(ModerationKind.csam, PlausibilityCase.parse);
  late final List<(ModerationObject, PlausibilityVerdictObject)>
      plausibilityVerdicts =
      _of(ModerationKind.csam, PlausibilityVerdictObject.parse);
  late final List<(ModerationObject, CsamAppeal)> appeals =
      _of(ModerationKind.csam, CsamAppeal.parse);

  /// The held directory entry per channel (hex): its frame and the entry.
  late final Map<String, (ModerationObject, DirectoryEntry)> entries = {
    for (final o in _store.heldOf(ModerationKind.directoryEntry))
      if (DirectoryEntry.parse(o.body) case final e?) e.channelIdHex: (o, e),
  };

  /// Every verdict in effect with what it keeps of its case — the no-repeat
  /// and the spent reports outlive the case (§16.4).
  late final List<(Verdict, CheckedFacts)> effective =
      p.desk.effectiveVerdicts();

  /// The action verdicts in effect, as the service reads them
  /// ([ModerationDesk.actionVerdicts]).
  late final List<ActionVerdict> actionVerdicts = p.desk.actionVerdicts();

  /// The consequences of every held action verdict (the halving, §16.4
  /// "Limit of enforcement" (2)).
  late final ConsequenceView consequences = ConsequenceView(
      verdicts: actionVerdicts, periods: p.consequencePeriods);

  /// The channel (hex) an object belongs to, `null` for none.
  String? channelOf(ModerationObject o) {
    final b = o.body;
    switch (o.kind) {
      case ModerationKind.report:
        return ChannelReport.read(o.bytes)?.channelIdHex;
      case ModerationKind.directoryEntry:
        return DirectoryEntry.parse(b)?.channelIdHex;
      case ModerationKind.caseFile:
        final c = CaseFile.parse(b);
        return c == null ? null : bytesToHex(c.channelId);
      case ModerationKind.caseHead:
        final h = CaseHead.parse(b);
        return h == null ? null : bytesToHex(h.channelId);
      case ModerationKind.verdict:
        final v = Verdict.parse(b);
        return v == null ? null : bytesToHex(v.channelId);
      case ModerationKind.closure:
        final c = Closure.parse(b);
        return c == null ? null : bytesToHex(c.channelId);
      case ModerationKind.objection:
        return Objection.parse(b)?.channelIdHex;
      case ModerationKind.resolution:
        return Resolution.parse(b)?.channelIdHex;
      case ModerationKind.vote:
        final v = JuryVote.parse(b);
        if (v == null) return null;
        final id = bytesToHex(v.caseId);
        for (final (_, c) in cases) {
          if (bytesToHex(c.roundZeroHash) == id) return bytesToHex(c.channelId);
        }
        for (final (_, c) in plausibilityCases) {
          if (bytesToHex(c.roundZeroHash) == id) return bytesToHex(c.channelId);
        }
        return null;
      case ModerationKind.consumption:
        // The bond touches every channel its reporter reported on; the
        // channel of the CSAM report it names is the one it starts.
        final named = CsamConsumption.parse(b)?.report;
        final c = named == null
            ? null
            : _store.objectOf(ModerationProcedure._id16(named));
        return c == null ? null : ChannelReport.read(c)?.channelIdHex;
      case ModerationKind.csam:
        return switch (csamTypeOf(b)) {
          CsamObjectType.tempHide ||
          CsamObjectType.quorumProof =>
            _hex(CsamQuorumObject.parse(b)?.channelId),
          CsamObjectType.appeal => _hex(CsamAppeal.parse(b)?.channelId),
          CsamObjectType.plausibilityCase =>
            _hex(PlausibilityCase.parse(b)?.channelId),
          CsamObjectType.plausibilityVerdict =>
            _hex(PlausibilityVerdictObject.parse(b)?.channelId),
          null => null,
        };
    }
    return null;
  }

  static String? _hex(Uint8List? b) => b == null ? null : bytesToHex(b);

  /// Every channel this device holds a report, a case, a verdict or a
  /// CSAM object of — what an edge or an opening looks at.
  Iterable<String> get channels => {
        for (final (_, r) in reports) r.channelIdHex,
        for (final (_, c) in cases) bytesToHex(c.channelId),
        for (final (_, v) in verdicts) bytesToHex(v.channelId),
        for (final (_, q) in csamQuorum) bytesToHex(q.channelId),
        for (final (_, a) in appeals) bytesToHex(a.channelId),
      };
}
