/// The juror pull (v4_2 §16.4 "Pull instead of push", "The case head";
/// §16.0 "Holders"; §28.8 "Logging requirement"). Moderation block B6, S444.
///
/// §16.4: "No one addresses the drawn candidates. A desktop holds every
/// case; a phone learns of a new case of its language from its case head,
/// recomputes H against the registrations of its language it holds, and
/// locally determines whether its pseudonym was drawn. It fetches the full
/// case only once it is actually affected — and checks it against at least
/// 2 independent holders. … The request then appears in the UI as a locally
/// computed template — there is no directed delivery path or receive
/// capability."
///
/// What this file decides, and nothing more:
///
///   * PHONE — a held case head ([JurorPull.headHeld]) whose round draws one
///     of this device's role pseudonyms by the registrations it holds
///     ([CaseHead.worthFetching], the tolerance band of block B5) marks the
///     case's identifier as pulled; the moderation store asks
///     [JurorPull.isPulled] ([ModerationStore.pulled]) and only then
///     fetches the case. The store keeps a fetched case only once
///     [JurorPull.admit] accepted it ([ModerationStore.pulledCheck]; B6
///     question 4, owner S444 E-15 B): it must be the one the head names
///     ([CaseHead.names]: every field and the SHA-256) and its latest round
///     must have one of this device's pseudonyms in its ring — else it is
///     discarded, goes into the not-held set and never into the part of the
///     budget that does not give way (§16.4 "no flooding eviction"). A kept
///     case ([JurorPull.caseHeld]) counts as checked once at least
///     [JurorPull.holdersAtLeast] holders held it: distinct nodes — the node
///     it was fetched from and every node that named its identifier
///     ([JurorPull.named]; a node names only what it holds, §16.0) — or
///     distinct witness keys other than this device's among the
///     attestations the store keeps of it (§16.0 "The attestation": only a
///     holder attests), whichever is more.
///   * DESKTOP — holds every case; a held case is its own evidence, no
///     fetch, no head needed.
///   * THE TEMPLATE — once a checked case's latest round has the pseudonym
///     in its ring ([CaseFile.ringOf]), a [JurorTemplate] is formed once per
///     case round and identity, handed to `onTemplate` and written as the
///     event line "request drawn" of §28.8 ([jurorEventLine]).
///   * ONE PLACEMENT PER PROCEDURE — of two checked cases of the same
///     channel, category and report set one holds ([CaseFile.holdsAgainst]);
///     "the other is not drawn for" (§16.4 "The case"): it forms no
///     template, and one formed before is taken back ([JurorPull
///     .onWithdrawn]). A case not checked yet displaces nothing.
///   * AFTER A START — pulled identifiers, fetched cases, holders and
///     templates live in memory only; [JurorPull.restore] derives them again
///     from what the store holds (B6 question 5, owner S444 E-15 B: no new
///     storage area): the held case heads pull again, the held cases are
///     decided again with the holders their attestations name. A template
///     formed again reaches `onTemplate` but writes no second event line —
///     the request was drawn before the start.
///
///   * THE PLAUSIBILITY JURY (§16.6 "Admin appeal and content-blind
///     plausibility jury"; S446 P1) — "Selection and size: identical to the
///     standard procedure", so a held plausibility case
///     ([plausibilityCaseHeld]) whose latest round has one of this device's
///     pseudonyms in its ring forms a template too — a content-blind one
///     ([JurorTemplate.plausibility]): channel name and description from the
///     directory entry the case carries and the reporters' text
///     descriptions; no evidence-post reference, no report, no rating ("It
///     sees exclusively: channel name, description, posting frequency, and
///     the reporters' text descriptions"; the posting frequency is read when
///     the request opens, `channelPostingFrequency`). Before the template
///     the draw is checked (`plausibilityDrawRefusal`), and against the
///     appeal it names when that is held (`checkPlausibilityCase`). A phone
///     holds the CSAM objects of its languages (`ModerationKind
///     .languageBound`), so no case head is needed to pull it; like a pulled
///     case it is checked against at least [JurorPull.holdersAtLeast]
///     holders (nodes that named it, witness keys of its attestations).
///
/// No traffic and no clock (CLAUDE.md rule 5): everything here answers an
/// event the transport or the store already has — a head held, an
/// identifier named, an object fetched. Fetching itself is the transport's
/// (`0x92`, §16.0).
library;

import 'dart:math' show max;
import 'dart:typed_data';

import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/moderation/case_file.dart';
import 'package:cleona/core/moderation/case_head.dart';
import 'package:cleona/core/moderation/csam_objects.dart'
    show CsamAppeal, CsamObjectType, PlausibilityCase, csamTypeOf;
import 'package:cleona/core/moderation/csam_procedure.dart'
    show checkPlausibilityCase, plausibilityDrawRefusal;
import 'package:cleona/core/moderation/directory_entry.dart';
import 'package:cleona/core/moderation/jury_selection.dart';
import 'package:cleona/core/moderation/jury_vote.dart' show compareBytes;
import 'package:cleona/core/moderation/moderation_config.dart'
    show ReportCategory;
import 'package:cleona/core/moderation/moderation_events.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart';
import 'package:cleona/core/moderation/verdict.dart' show CaseNaming;
import 'package:cleona/core/util/hex.dart' show bytesToHex;
import 'package:mycelium/durable_id.dart';

/// One role pseudonym of this device (one per identity, §16.5).
class JurorSelf {
  /// The identity the pseudonym belongs to (local only, never logged).
  final String identityId;
  final Uint8List pseudonym;

  JurorSelf(this.identityId, this.pseudonym);

  late final Uint8List recordId = registrationRecordId(pseudonym);
}

/// The locally computed template of a drawn request (§16.4): what the
/// "Requests" tab shows. The jury sees exactly channel name, description,
/// language, content rating, the evidence posts and the category (§16.4).
/// A request of the plausibility jury ([plausibility], §16.6) carries no
/// evidence and no rating, but the reporters' text descriptions.
class JurorTemplate {
  /// The procedure (`CaseNaming.standard.caseId`, 32 B); of a plausibility
  /// case its round-0 hash (`plausibilityCaseRef`).
  final Uint8List caseId;

  /// The `reportId` of the verdict core hash (`CaseNaming`, 32 B); of a
  /// plausibility case the appeal's SHA-256.
  final Uint8List reportId;

  /// A request of the content-blind plausibility jury (§16.6): [evidence]
  /// is empty, [rating] `null`, [category] is CSAM only for the event line.
  final bool plausibility;

  /// Of a plausibility case: the reporters' text descriptions it carries
  /// ("of what they claim to have seen", §16.6); empty otherwise.
  final List<String> reporterDescriptions;

  /// SHA-256 of the case in this round — what its case head names.
  final Uint8List caseHash;
  final Uint8List channelId;
  final ReportCategory category;
  final String language;
  final int day;
  final int juryRound;
  final int jurySize;
  final List<Uint8List> evidence;

  /// From the channel's directory entry the case carries; `null` when it
  /// does not parse as one.
  final String? channelName;
  final String? channelDescription;
  final DirectoryRating? rating;

  /// The drawn identity of this device.
  final String identityId;

  /// The minute the template was formed (local, not a deadline: the juror
  /// timeout counts from the age of the case or its head, §16.4).
  final int formedMinute;

  /// Distinct holders the case was checked at (0 on a desktop).
  final int holders;

  JurorTemplate._({
    required this.caseId,
    required this.reportId,
    required this.caseHash,
    required this.channelId,
    required this.category,
    required this.language,
    required this.day,
    required this.juryRound,
    required this.jurySize,
    required this.evidence,
    required this.channelName,
    required this.channelDescription,
    required this.rating,
    required this.identityId,
    required this.formedMinute,
    required this.holders,
    this.plausibility = false,
    this.reporterDescriptions = const [],
  });

  /// One template per case round and identity.
  String get key => '${bytesToHex(caseHash)}/$identityId';
}

/// What became of a fetched or held case.
enum JurorCaseOutcome {
  /// A template was formed (or existed already).
  template,

  /// Checked, but no pseudonym of this device is in the round's ring.
  notDrawn,

  /// A phone: no held case head draws this device for it.
  notPulled,

  /// The case is not the one its head names — discarded.
  headMismatch,

  /// A phone: fewer than [JurorPull.holdersAtLeast] holders so far.
  awaitingHolders,

  /// Not a case.
  malformed,

  /// A plausibility case whose draw does not check, or that does not check
  /// against the held appeal it names — no template.
  invalid,

  /// Another placement of the same procedure holds (§16.4 "The case") — no
  /// template.
  yields,
}

class _Pulled {
  final CaseHead head;
  final Set<String> holders = {};
  CaseFile? fetched;
  _Pulled(this.head);
}

/// A plausibility case a phone holds and that draws this device, waiting
/// for its holders.
class _HeldPlausibility {
  final PlausibilityCase c;
  final Set<String> holders = {};
  _HeldPlausibility(this.c);
}

class JurorPull {
  /// §16.4: "checks it against at least 2 independent holders".
  static const int holdersAtLeast = 2;

  final bool phone;

  /// The role pseudonyms of this device's identities, asked when needed.
  final Iterable<JurorSelf> Function() selves;

  /// The record IDs of the candidate registrations of [language] for the
  /// selection period [day] that this device holds (B5 `CandidateSet`).
  final Iterable<Uint8List> Function(String language, int day) candidates;

  final CaseNaming naming;
  final void Function(JurorTemplate t)? onTemplate;

  /// The case with this [JurorTemplate.caseId] yields to another placement
  /// of its procedure: a request formed for it before is not to be asked any
  /// more. Repeated at every [restore].
  final void Function(Uint8List caseId)? onWithdrawn;

  /// The reports an appeal is about, `null` while one is not held here
  /// (`appealedReports`): a juror is not asked about descriptions the
  /// reports do not state.
  final List<CarriedReport>? Function(CsamAppeal appeal)? appealedReportsOf;
  final int Function() _nowMinute;
  final CLogger _log;

  /// Pulled identifiers (16 B hash, hex) → the head that drew this device.
  final Map<String, _Pulled> _pulled = {};
  final Map<String, JurorTemplate> _templates = {};

  /// Procedure (channel, category, report set) → the checked placement that
  /// holds among those seen (§16.4 "The case").
  final Map<String, CaseFile> _holding = {};

  /// Plausibility cases (16 B hash, hex) a phone holds that draw this
  /// device, while fewer than [holdersAtLeast] holders are known.
  final Map<String, _HeldPlausibility> _plausibility = {};

  /// The store this pull is attached to — the source of a held case's
  /// attestations (holders) and of [restore].
  ModerationStore? _store;

  /// While [restore] runs: a template formed again writes no event line.
  bool _restoring = false;

  JurorPull({
    required this.phone,
    required this.selves,
    required this.candidates,
    this.naming = CaseNaming.standard,
    this.onTemplate,
    this.onWithdrawn,
    this.appealedReportsOf,
    int Function()? nowMinute,
    String? profileDir,
  })  : _nowMinute = nowMinute ??
            (() => DateTime.now().toUtc().millisecondsSinceEpoch ~/
                Duration.millisecondsPerMinute),
        _log = CLogger.get('moderation', profileDir: profileDir);

  /// Hooks the answer "drawn for this case?" ([ModerationStore.pulled],
  /// B1) and the check of a fetched case before it is kept
  /// ([ModerationStore.pulledCheck], B6 question 4) into [store].
  void attach(ModerationStore store) {
    _store = store;
    store.pulled = isPulled;
    store.pulledCheck = admit;
  }

  /// The check a phone's store asks before it keeps a fetched case (B6
  /// question 4): `null` when [o] is the case the pulling head names and
  /// its latest round has one of this device's pseudonyms in its ring; else
  /// the reason — the identifier is then no longer pulled, and the store
  /// puts it into the not-held set. A genuine head that names it later
  /// pulls it again.
  String? admit(ModerationObject o) {
    final c = o.kind == ModerationKind.caseFile ? CaseFile.parse(o.body) : null;
    if (c == null) return 'not a case';
    final idHex = bytesToHex(o.hash);
    final p = _pulled[idHex];
    if (p == null) return 'case not drawn for this device';
    return switch (_vet(idHex, p, c)) {
      null => null,
      JurorCaseOutcome.headMismatch => 'not the case its head names',
      _ => 'no pseudonym of this device in the ring of its round',
    };
  }

  /// Re-derives after a start what this pull keeps in memory only (B6
  /// question 5, owner S444 E-15 B — no new storage area): attaches to
  /// [store]; on a phone every held case head pulls again ([headHeld]);
  /// every held case is decided again ([caseHeld]) with the holders its
  /// attestations name, the earlier placement of a procedure first — so one
  /// that yields forms no template on the way. Templates formed again reach
  /// `onTemplate` without a second §28.8 event line. Returns the number of
  /// templates held after it.
  int restore(ModerationStore store) {
    attach(store);
    _restoring = true;
    try {
      if (phone) {
        for (final o in store.heldOf(ModerationKind.caseHead)) {
          final head = CaseHead.parse(o.body);
          if (head != null) headHeld(head);
        }
      }
      final cases = [
        for (final o in store.heldOf(ModerationKind.caseFile))
          if (CaseFile.parse(o.body) case final c?) (c, o.bytes),
      ]..sort((a, b) {
          if (a.$1.day != b.$1.day) return a.$1.day.compareTo(b.$1.day);
          final h = compareBytes(a.$1.roundZeroHash, b.$1.roundZeroHash);
          return h != 0 ? h : a.$1.juryRound.compareTo(b.$1.juryRound);
        });
      for (final (_, bytes) in cases) {
        caseHeld(bytes);
      }
      for (final o in store.heldOf(ModerationKind.csam)) {
        if (csamTypeOf(o.body) == CsamObjectType.plausibilityCase) {
          plausibilityCaseHeld(o.bytes);
        }
      }
    } finally {
      _restoring = false;
    }
    return _templates.length;
  }

  /// Whether this device is drawn for the case named by [id].
  bool isPulled(DurableId id) =>
      id.channel == kChannelModeration &&
      moderationKindOf(id.kindSize) == ModerationKind.caseFile &&
      _pulled.containsKey(bytesToHex(id.hash));

  /// The templates formed so far, newest first.
  List<JurorTemplate> get templates => _templates.values.toList()
    ..sort((a, b) => b.formedMinute.compareTo(a.formedMinute));

  /// A case head of this device's languages is held. On a phone: whether
  /// its round may draw one of this device's pseudonyms — then the case is
  /// pulled. A desktop holds the case anyway and answers `false`.
  bool headHeld(CaseHead head) {
    if (!phone) return false;
    final held = candidates(head.language, head.day).toList();
    final drawn = selves().any((s) =>
        head.worthFetching(ownRecordId: s.recordId, heldCandidates: held));
    if (!drawn) return false;
    final idHex = bytesToHex(Uint8List.sublistView(head.caseHash, 0, 16));
    _pulled.putIfAbsent(idHex, () => _Pulled(head));
    _log.debug('moderation: case ${idHex.substring(0, 8)} pulled '
        '(round ${head.juryRound})');
    return true;
  }

  /// [node] named the identifier [id] — it holds the object (§16.0). Counts
  /// as a holder of a pulled case.
  void named(DurableId id, String node) {
    final waiting = id.channel == kChannelModeration
        ? _plausibility[bytesToHex(id.hash)]
        : null;
    if (waiting != null) {
      if (waiting.holders.add(node)) _decidePlausibility(waiting);
      return;
    }
    final p = _pulled[bytesToHex(id.hash)];
    if (p == null || !isPulled(id)) return;
    if (!p.holders.add(node)) return;
    final c = p.fetched;
    if (c != null) _decide(c, p);
  }

  /// The case [frame] (a moderation frame) is held — fetched from
  /// [fromNode] on a phone, any held case on a desktop.
  JurorCaseOutcome caseHeld(Uint8List frame, {String? fromNode}) {
    final o = ModerationObject.parse(frame);
    final c = o == null || o.kind != ModerationKind.caseFile
        ? null
        : CaseFile.parse(o.body);
    if (c == null) return JurorCaseOutcome.malformed;
    if (!phone) return _decide(c, null);
    final idHex = bytesToHex(objectHash(frame));
    final p = _pulled[idHex];
    if (p == null) return JurorCaseOutcome.notPulled;
    final refused = _vet(idHex, p, c);
    if (refused != null) return refused;
    if (fromNode != null) p.holders.add(fromNode);
    p.fetched = c;
    return _decide(c, p);
  }

  /// The plausibility case [frame] (a moderation frame of kind
  /// [ModerationKind.csam]) is held — fetched from [fromNode] or taken from
  /// the holdings (§16.6). A case whose latest round has none of this
  /// device's pseudonyms in its ring forms nothing; one whose draw does not
  /// check, or that does not check against the held appeal it names, is
  /// [JurorCaseOutcome.invalid]. A desktop forms the template at once; a
  /// phone once [holdersAtLeast] holders are known (as a pulled case).
  JurorCaseOutcome plausibilityCaseHeld(Uint8List frame, {String? fromNode}) {
    final o = ModerationObject.parse(frame);
    final c = o == null ||
            o.kind != ModerationKind.csam ||
            csamTypeOf(o.body) != CsamObjectType.plausibilityCase
        ? null
        : PlausibilityCase.parse(o.body);
    if (c == null) return JurorCaseOutcome.malformed;
    if (!_drawnInRing(c.ringOf(c.juryRound))) return JurorCaseOutcome.notDrawn;
    final refusal = _plausibilityRefusal(c);
    if (refusal != null) {
      _log.warn('moderation: plausibility case ${_short(c.hash)} — no '
          'template: $refusal');
      return JurorCaseOutcome.invalid;
    }
    final waiting = _HeldPlausibility(c);
    if (!phone) return _decidePlausibility(waiting);
    final idHex = bytesToHex(o!.hash);
    final held = _plausibility.putIfAbsent(idHex, () => waiting);
    if (fromNode != null) held.holders.add(fromNode);
    return _decidePlausibility(held);
  }

  /// `null` when the draw of [c] checks (`plausibilityDrawRefusal`) and —
  /// where the attached store holds the appeal it names — the case checks
  /// against that appeal (`checkPlausibilityCase`, "what a drawn juror runs
  /// before voting"); else the reason.
  String? _plausibilityRefusal(PlausibilityCase c) {
    final frame = _store?.objectOf(
        Uint8List.sublistView(c.appeal, 0, kIdentifierHashBytes));
    final o = frame == null ? null : ModerationObject.parse(frame);
    final appeal = o == null || o.kind != ModerationKind.csam
        ? null
        : CsamAppeal.parse(o.body);
    if (appeal == null || bytesToHex(appeal.hash) != bytesToHex(c.appeal)) {
      return plausibilityDrawRefusal(c);
    }
    return checkPlausibilityCase(c,
        appeal: appeal, targetReports: appealedReportsOf?.call(appeal));
  }

  JurorCaseOutcome _decidePlausibility(_HeldPlausibility p) {
    final c = p.c;
    final holders =
        phone ? max(p.holders.length, _witnessesOfObject(c.object)) : 0;
    if (phone && holders < holdersAtLeast) {
      _log.debug('moderation: plausibility case ${_short(c.hash)} held by '
          '$holders holder(s), waiting for $holdersAtLeast');
      return JurorCaseOutcome.awaitingHolders;
    }
    if (phone) _plausibility.remove(bytesToHex(c.object.hash));
    final ring = {for (final pk in c.ringOf(c.juryRound)) bytesToHex(pk)};
    var outcome = JurorCaseOutcome.notDrawn;
    for (final s in selves()) {
      if (!ring.contains(bytesToHex(s.pseudonym))) continue;
      outcome = JurorCaseOutcome.template;
      _formPlausibility(c, s, holders);
    }
    return outcome;
  }

  void _formPlausibility(PlausibilityCase c, JurorSelf s, int holders) {
    final key = '${bytesToHex(c.hash)}/${s.identityId}';
    if (_templates.containsKey(key)) return;
    final entry = _directoryEntryOf(c.channelEntry);
    // §16.6 "Content blindness": no evidence, no report, no rating — the
    // channel name and description, and the reporters' descriptions.
    final t = JurorTemplate._(
      caseId: c.roundZeroHash,
      reportId: c.appeal,
      caseHash: c.hash,
      channelId: c.channelId,
      category: ReportCategory.illegalCSAM,
      language: c.language,
      day: c.day,
      juryRound: c.juryRound,
      jurySize: c.jurySize,
      evidence: const [],
      channelName: entry?.name,
      channelDescription: entry?.description,
      rating: null,
      identityId: s.identityId,
      formedMinute: _nowMinute(),
      holders: holders,
      plausibility: true,
      reporterDescriptions: List.unmodifiable(c.descriptions),
    );
    _templates[key] = t;
    if (_restoring) {
      _log.debug('moderation: template of plausibility case ${_short(c.hash)} '
          '(round ${c.juryRound}) formed again after a start');
    } else {
      _log.info(jurorEventLine(t));
    }
    onTemplate?.call(t);
  }

  bool _drawnInRing(List<Uint8List> ringKeys) {
    final ring = {for (final pk in ringKeys) bytesToHex(pk)};
    return selves().any((s) => ring.contains(bytesToHex(s.pseudonym)));
  }

  /// Whether the pulled case [c] is this device's (B6 question 4): the one
  /// [p]'s head names, with one of this device's pseudonyms in the ring of
  /// its latest round. `null`: it is; else the outcome, and [idHex] is no
  /// longer pulled.
  JurorCaseOutcome? _vet(String idHex, _Pulled p, CaseFile c) {
    final JurorCaseOutcome refused;
    if (!p.head.names(c)) {
      refused = JurorCaseOutcome.headMismatch;
      _log.warn('moderation: case ${idHex.substring(0, 8)} discarded — '
          'it is not the case its head names');
    } else if (!_drawnIn(c)) {
      refused = JurorCaseOutcome.notDrawn;
      _log.debug('moderation: case ${idHex.substring(0, 8)} discarded — '
          'no pseudonym of this device in the ring of round ${c.juryRound}');
    } else {
      return null;
    }
    _pulled.remove(idHex);
    return refused;
  }

  bool _drawnIn(CaseFile c) {
    final ring = {for (final pk in c.ringOf(c.juryRound)) bytesToHex(pk)};
    return selves().any((s) => ring.contains(bytesToHex(s.pseudonym)));
  }

  /// Distinct witness keys other than this device's among the attestations
  /// the attached store keeps of [c] — each written by a holder (§16.0 "The
  /// attestation"). 0 without a store.
  int _witnessesOf(CaseFile c) => _witnessesOfObject(c.object);

  int _witnessesOfObject(ModerationObject o) {
    final store = _store;
    if (store == null) return 0;
    final attestations = store.attestationsOf(o.id());
    if (attestations.isEmpty) return 0;
    final own = bytesToHex(store.witnessPublicKey);
    return {
      for (final a in attestations)
        if (a.witnessKey != own) a.witnessKey,
    }.length;
  }

  JurorCaseOutcome _decide(CaseFile c, _Pulled? p) {
    final holders =
        p == null ? 0 : max(p.holders.length, _witnessesOf(c));
    if (p != null && holders < holdersAtLeast) {
      _log.debug('moderation: case ${_short(c.hash)} held by '
          '$holders holder(s), waiting for $holdersAtLeast');
      return JurorCaseOutcome.awaitingHolders;
    }
    if (_yields(c)) return JurorCaseOutcome.yields;
    final ring = {for (final pk in c.ringOf(c.juryRound)) bytesToHex(pk)};
    var outcome = JurorCaseOutcome.notDrawn;
    for (final s in selves()) {
      if (!ring.contains(bytesToHex(s.pseudonym))) continue;
      outcome = JurorCaseOutcome.template;
      _form(c, s, holders);
    }
    return outcome;
  }

  /// §16.4 "The case": whether another placement of [c]'s procedure holds
  /// against it. The one that yields — [c] or the one that held so far — is
  /// taken back.
  bool _yields(CaseFile c) {
    final reports = c.reportHashes.toList()..sort();
    final key = '${bytesToHex(c.channelId)}|${c.category}|${reports.join()}';
    final prior = _holding[key];
    if (prior != null && !c.holdsAgainst(prior)) {
      _withdraw(c); // a request may be stored from an earlier version
      return true;
    }
    _holding[key] = c;
    if (prior != null &&
        bytesToHex(prior.roundZeroHash) != bytesToHex(c.roundZeroHash)) {
      _withdraw(prior);
    }
    return false;
  }

  void _withdraw(CaseFile c) {
    final caseId = naming.caseId(c);
    final idHex = bytesToHex(caseId);
    _templates.removeWhere(
        (_, t) => !t.plausibility && bytesToHex(t.caseId) == idHex);
    final line = 'moderation: case ${idHex.substring(0, 16)} yields to '
        'another placement of its procedure — no request';
    _restoring ? _log.debug(line) : _log.info(line);
    onWithdrawn?.call(caseId);
  }

  void _form(CaseFile c, JurorSelf s, int holders) {
    final key = '${bytesToHex(c.hash)}/${s.identityId}';
    if (_templates.containsKey(key)) return;
    final entry = _directoryEntryOf(c.channelEntry);
    final t = JurorTemplate._(
      caseId: naming.caseId(c),
      reportId: naming.reportId(c),
      caseHash: c.hash,
      channelId: c.channelId,
      category: ReportCategory.values[c.category],
      language: c.language,
      day: c.day,
      juryRound: c.juryRound,
      jurySize: c.jurySize,
      evidence: List.unmodifiable(c.evidence),
      channelName: entry?.name,
      channelDescription: entry?.description,
      rating: entry?.rating,
      identityId: s.identityId,
      formedMinute: _nowMinute(),
      holders: holders,
    );
    _templates[key] = t;
    if (_restoring) {
      _log.debug('moderation: template of case ${_short(c.hash)} '
          '(round ${c.juryRound}) formed again after a start');
    } else {
      _log.info(jurorEventLine(t));
    }
    onTemplate?.call(t);
  }

  static String _short(Uint8List h) => bytesToHex(h).substring(0, 16);
}

/// The §28.8 event line of a drawn request (report created → case formed →
/// REQUEST DRAWN → vote cast → verdict closed). Public objects only — no
/// pseudonym, no identity.
String jurorEventLine(JurorTemplate t) =>
    moderationEventLine(ModerationEvent.requestDrawn, {
      'case': bytesToHex(t.caseId).substring(0, 16),
      'round': t.juryRound,
      'channel': bytesToHex(t.channelId).substring(0, 16),
      'category': t.category.name,
      'language': t.language,
      'day': t.day,
      'jurySize': t.jurySize,
      'holders': t.holders,
    });

/// The channel's directory entry inside a case (block B3): a moderation
/// frame of that kind or the bare entry; `null` for anything else.
DirectoryEntry? _directoryEntryOf(Uint8List bytes) {
  final o = ModerationObject.parse(bytes);
  if (o != null) {
    return o.kind == ModerationKind.directoryEntry
        ? DirectoryEntry.parse(o.body)
        : null;
  }
  return DirectoryEntry.parse(bytes);
}
