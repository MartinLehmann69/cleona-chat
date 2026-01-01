/// The holdings of the moderation channel on this device (v4_2 §16.0,
/// §16.4, §21.1, §21.3.1, §25.8; S442 B1, owner E-6 N-5 a, E-9 "B1=a",
/// E-10 a, E-15 O-11 a, E-18 O-19 a).
///
/// The channel is ONE channel of the durable-object class
/// ([kChannelModeration]); what this store decides for every object that
/// arrives (fetched, deposited, or built on this device):
///
///   * FRAMED — it is a moderation frame of a known kind
///     (`moderation_object.dart`);
///   * CHECKED — the kind's own check says it is valid (signature, proof,
///     limits) and, for a language-bound kind, names its languages. The
///     kinds are built by later building blocks (B2–B9); each hooks its
///     check in with [ModerationStore.setCheck]. A kind without a check is
///     not held here — neither kept nor rejected nor remembered as not held,
///     so an update that brings the check can still take it;
///   * HELD HERE — the holding rule of the device. A desktop holds every
///     kind (E-6 N-5 a). A phone (E-15 O-11 a, E-18 O-19 a) holds
///       - registrations, directory entries, case heads, verdicts, closures
///         and tombstones of ITS LANGUAGES ([ModerationStore.holdLanguages]:
///         the languages of its registration, without one the app
///         language),
///       - a full case only when it is drawn for it
///         ([ModerationStore.pulled], answered later by B5/B6 — until then
///         "not drawn") and the juror pull accepted the fetched case
///         ([ModerationStore.pulledCheck], B6 question 4),
///       - reports, votes and objections only its own
///         ([ModerationStore.offer] `own`),
///       - every object of its own, whatever kind and language (E-20 N-5 a,
///         N-6 a — its own consumption object included),
///       - nothing else (others' consumption objects);
///     others' reports, votes and consumption objects younger than 24 h it
///     carries in TRANSIT instead (owner E-24 "Q-2 a",
///     `moderation_transit.dart`): fetched, checked as held ones, named and
///     handed out, but not held — yet "each within the part of the budget it
///     draws on" (§16.0 "Holders"; owner S442 E-30 "NO-4 b"), trimmed or
///     refused with the held objects (below) — and from 24 h on not held;
///   * WITHIN ITS PART OF THE BUDGET — 6 / 2 / 2 MB (§21.3.1), on a phone
///     as on a desktop (O-11 a "Budget wie Desktop je Teil").
///
/// Four sets, as §16.0 and owner E-10 a separate them (a phone's transit
/// counts beside them as held while it lasts):
///   * HELD — kept from now on, named and handed out;
///   * REJECTED — fetched and refused (malformed, check failed, limit
///     exceeded): never fetched again; at most 100,000, the oldest leave
///     (§16.0);
///   * NOT HELD (E-10 a, phone only) — what the holding rule leaves to
///     others on purpose: an identifier of a kind the phone does not hold
///     or a case it is not drawn for (decided from the identifier, never
///     fetched), and an object of another language (fetched, checked, not
///     kept). 16 B per identifier, at most 100,000, the oldest leave. Unlike
///     a rejected identifier one that is not held MAY be fetched later: as
///     soon as the rule holds it (drawn, the languages changed) the
///     transport sees it as unknown again, and once kept it leaves the set;
///   * a kind without a check is in none of them (forgotten, §16.0
///     "heard but never delivered").
///
/// ── THE STATE ROOT ────────────────────────────────────────────────────────
///
/// SHA-256 over the sorted 16-byte hashes of held, rejected AND not held
/// (§16.0 "the identifiers it holds and has rejected", widened by E-10 a for
/// this channel only), and on a phone those in transit (E-24). A phone that
/// holds a part and a desktop that holds all of the same identifiers have
/// the same root — an object in transit counts as held, and when it leaves
/// the transit it counts as not held — so an edge between them answers
/// "same" in one packet. The system channels' root
/// (`system_object_store.dart`) is not touched.
///
/// ── WHEN A PART IS FULL ───────────────────────────────────────────────────
///
/// §21.1 priority 3: "on sub-budget overflow, trimming **within** the
/// sub-budget, newest-first by first-acceptance day"; §25.8: the overflow
/// is visible per part — trimmed or not, how many, and the first-acceptance
/// day of the newest object still held ([ModerationStore.budgetState]).
/// Cases, case heads, votes, verdicts, closures and tombstones never give
/// way: "there is no flooding eviction in the durable-object class" (§16.4
/// "Procedure duration"). So a newcomer that does not fit is refused —
/// itself the newest — and a held case, vote or verdict is never pushed out
/// by a flood of new objects. A trimmed or refused object goes into the
/// rejected set ("limit exceeded", §16.0); otherwise the next neighbour
/// naming it would make this node fetch it again (the V3 loop). The
/// first-acceptance day is the day this node accepted the object, or the
/// earlier day its attestations name (§16.0 "The attestation", B11: the
/// earliest of two under different witness keys). A report that a held
/// quorum proof or a held temp-hide object names is not trimmed while that
/// object is held (§16.4 "Eviction protection"; owner S444 E-13, gap 30a
/// F-7 and 30f F-38 a); a newcomer such an object names gives way only when
/// nothing else in the part can.
///
/// A phone's transit counts in the same parts ("each within the part of the
/// budget it draws on", §16.0 "Holders"): a report in transit is trimmed
/// with the held reports by the same order and the same protection, a vote
/// or consumption object in transit never gives way and a full middle part
/// refuses the newcomer, held or in transit. A trimmed or refused object in
/// transit goes into the rejected set as on a desktop. Its age for the
/// order is the one a held object has: the day this phone took it, moved
/// earlier by its attested minute. An object that moves from the transit
/// into the holdings leaves the transit before it is counted as held, so it
/// counts once.
///
/// A kind's check may also say NOT HELD (S444 gap 30a F-5): a directory
/// entry whose owner's publisher registration this holder does not hold
/// goes into the not-held set — on a desktop too — and waits there, not
/// fetched again, until [ModerationStore.releaseAwaiting] names what it
/// waits for. A check that depends on the object's age
/// ([ModerationStore.setAgedCheck]) is asked again once the attestations
/// give that age.
///
/// ── REPLACEMENT AND RETENTION (plan S444 K2) ──────────────────────────────
///
/// Per role pseudonym only the registration of the highest generation is
/// held (§16.5), per `channelId` only the directory entry of the highest
/// counter (§16.3); a version that is not higher than the held one, and the
/// held one once a higher one is kept, go into the rejected set (§16.0
/// "Rejected identifiers"). The middle part lets go what §16.4 "Procedure
/// duration" lets go — a closed procedure's case, case heads, votes and
/// closure, a temp-hide object and a consumption object after their
/// periods ([ModerationRetention]) — at an event ([ModerationStore.retire],
/// an arrival, the question at an edge), never on a clock; what it let go
/// goes into the rejected set ("does not fetch it again"). Verdicts,
/// tombstones and quorum proofs stay; objections and appeals are kept (see
/// report S444-P32-BAU-K2, question 1).
///
/// A phone fetches the case a verdict of its languages names
/// ([ModerationStore.fetchForVerdict]) and puts it back into the not-held
/// set once the verdict is checked ([ModerationStore.verdictChecked]).
///
/// ── ATTESTATIONS (S443 B11) ───────────────────────────────────────────────
///
/// This store is the [DurableAttesting] of the transport: it keeps, per held
/// object (persisted with it) and per object in transit (memory), the
/// attestations §16.0 asks for, writes this device's own under its witness
/// key ([DeviceStore.witnessSecretKey]) and answers the age anchor
/// ([ModerationStore.attestedMinuteOf]).
///
/// ── THE APPENDIX (plan S444 K2b) ──────────────────────────────────────────
///
/// It is also the [DurableAppendix] of the transport: a renewal of a
/// registration carries "generation 0 whole, with its attestations, outside
/// the signature" (§16.5), a renewed directory entry "that entry whole with
/// its attestations, outside its signed part" — the first entry of its name
/// (§16.3 "Name FCFS"). The store keeps that carried object with the held
/// one (persisted with it), hands it out with it, takes it from a fetch or
/// deposit after checking it ([CarriedFirstGeneration],
/// [CarriedNameOrigin]), and, when a held object is replaced by the next
/// version of its slot, makes the newcomer carry what the replaced one
/// gives: a generation 0 itself or the generation 0 it carried; an entry of
/// the directly preceding counter under the same name itself or the first
/// entry it carried. So a renewal keeps the pseudonym's age
/// ([registrationLineageOf]) and an entry the age of its name
/// ([carriedAttestedMinuteOf]) although only the newest version is held.
/// The carried object is in no set: it is not named, not attested and
/// counts in no part of the budget.
///
/// ── WHERE IT LIES ─────────────────────────────────────────────────────────
///
/// In the encrypted device database ([EncryptedStore], §21.4.1), as the
/// system channels lie (`system_object_store.dart`): areas
/// [DeviceStore.areaModerationObjects], [DeviceStore.areaModerationRejected],
/// [DeviceStore.areaModerationNotHeld], [DeviceStore.areaModerationTransit],
/// one row per object, written when it changes. No file beside it (§21.4.2). Without a database the holdings
/// live in memory only.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/log/clogger.dart';
// Read only, for the replacement rules (§16.3, §16.5), the retention
// (§16.4 "Procedure duration") and the eviction protection (§16.4): the
// kinds' structural parsers and their periods. These files import this one
// back for the check types — a cycle Dart resolves.
import 'package:cleona/core/moderation/case_file.dart' show CaseFile;
import 'package:cleona/core/moderation/case_head.dart' show CaseHead;
import 'package:cleona/core/moderation/channel_report.dart' show ReportRules;
import 'package:cleona/core/moderation/consequences.dart'
    show ConsequencePeriods;
import 'package:cleona/core/moderation/csam_objects.dart'
    show
        CsamObjectType,
        CsamQuorumObject,
        PlausibilityCase,
        PlausibilityVerdictObject;
import 'package:cleona/core/moderation/csam_procedure.dart' show CsamPeriods;
import 'package:cleona/core/moderation/directory_entry.dart'
    show CarriedNameOrigin, DirectoryEntry;
import 'package:cleona/core/moderation/jury_vote.dart' show JuryVote;
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/registration.dart'
    show
        CarriedFirstGeneration,
        Registration,
        RegistrationAges,
        RegistrationLineage;
import 'package:cleona/core/moderation/seat_ledger.dart' show JuryPeriods;
import 'package:cleona/core/moderation/verdict.dart' show Closure, Verdict;
import 'package:cleona/core/moderation/moderation_transit.dart';
import 'package:cleona/core/storage/device_store.dart';
import 'package:cleona/core/storage/encrypted_store.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex, hexToBytes;
import 'package:mycelium/durable_appendix.dart' show DurableAppendix;
import 'package:mycelium/durable_attestation.dart';
import 'package:mycelium/durable_id.dart';
import 'package:mycelium/durable_packets.dart' show kDurableObjectAtMost;
import 'package:mycelium/durable_questions.dart' show DurableOwnLacking;
import 'package:mycelium/trace.dart' show traceOn;

/// What a kind's check says about a body: valid, refused, or not held —
/// the check cannot decide yet because something it needs is not held on
/// this device (owner S444 E-13, normative gap 30a F-5: a directory entry
/// whose owner's publisher registration the holder does not hold).
class ModerationCheckResult {
  /// `null`: not refused.
  final String? refusal;

  /// Not `null`: not held — why. The store puts the identifier into the
  /// not-held set (§16.0 "Not held"), never into the rejected set, so it is
  /// fetched again once what it waits for arrives
  /// ([ModerationStore.releaseAwaiting]).
  final String? incomplete;

  /// For a not-held result: the key of what the object waits for (a
  /// directory entry: its owner's publisher pseudonym), or `null`.
  final Uint8List? awaiting;

  /// The languages the object belongs to (ISO 639-1, lower case). A check
  /// of a language-bound kind ([ModerationKind.languageBound]) names at
  /// least one: a registration its languages, a directory entry, case head,
  /// verdict, closure or tombstone the channel's. Empty for every other
  /// kind. A valid object of a language-bound kind whose check names none
  /// is refused on every device ("no language"), so that phones and
  /// desktops decide it alike.
  final Set<String> languages;

  ModerationCheckResult.valid({Iterable<String> languages = const []})
      : refusal = null,
        incomplete = null,
        awaiting = null,
        languages = {for (final l in languages) l.toLowerCase()};
  const ModerationCheckResult.refused(String this.refusal)
      : incomplete = null,
        awaiting = null,
        languages = const {};

  /// Not held for now: [languages] as for a valid object (a phone decides
  /// by them once what is missing arrived), [awaiting] what is missing.
  ModerationCheckResult.notHeld(String this.incomplete,
      {Iterable<String> languages = const [], Uint8List? awaiting})
      : refusal = null,
        awaiting = awaiting == null ? null : Uint8List.fromList(awaiting),
        languages = {for (final l in languages) l.toLowerCase()};

  bool get valid => refusal == null && incomplete == null;
  bool get notHeld => incomplete != null;
}

/// The check of one kind over the body of a frame (B2–B9 hook in here).
typedef ModerationCheck = ModerationCheckResult Function(Uint8List body);

/// A check that depends on the age of the object (§16.0: the minute its
/// age counts from). [ageMinute] is that minute once two attestations under
/// different witness keys name it ([attestedMinute]); `null` while the
/// object has no attested age yet (on admission — the transport offers an
/// object before it meets the attestations that came with it). The store
/// asks again whenever the attested minute is set or moves earlier
/// ([ModerationStore.setAgedCheck]).
typedef ModerationAgedCheck = ModerationCheckResult Function(
    Uint8List body, int? ageMinute);

enum ModerationOutcome { kept, rejected, notHeld, inTransit }

/// The outcome of an admission and why.
class ModerationAdmission {
  final ModerationOutcome outcome;
  final String? reason;

  const ModerationAdmission.kept()
      : outcome = ModerationOutcome.kept,
        reason = null;

  /// Checked and carried in transit by a phone (E-24): named and handed
  /// out for the rest of its 24 h, not held.
  const ModerationAdmission.inTransit()
      : outcome = ModerationOutcome.inTransit,
        reason = null;
  const ModerationAdmission.rejected(String this.reason)
      : outcome = ModerationOutcome.rejected;
  const ModerationAdmission.notHeld(String this.reason)
      : outcome = ModerationOutcome.notHeld;

  bool get kept => outcome == ModerationOutcome.kept;

  /// Kept or carried in transit: this device names and hands it out.
  bool get handedOut => kept || outcome == ModerationOutcome.inTransit;

  @override
  String toString() => reason == null ? outcome.name : '${outcome.name}: $reason';
}

/// One part of the budget as §25.8 shows it.
class ModerationBudgetState {
  /// Held and in transit together.
  final int bytes;
  final int limit;

  /// Objects trimmed out of this part since start (memory), held or in
  /// transit.
  final int trimmed;

  /// First-acceptance day (days since 1970, UTC) of the newest object still
  /// held or carried in transit in this part; `null` when it has none.
  final int? newestHeldDay;

  /// Of [bytes], what a phone carries in transit (E-24); 0 on a desktop.
  final int transitBytes;

  const ModerationBudgetState(
      this.bytes, this.limit, this.trimmed, this.newestHeldDay,
      {this.transitBytes = 0});
}

/// The language code a language setting stands for: `pt_BR` → `pt`.
String? moderationLanguageOf(String? code) {
  if (code == null) return null;
  final l = code.split(RegExp('[_-]')).first.trim().toLowerCase();
  return l.isEmpty ? null : l;
}

/// The periods after which the store lets objects of the middle part go
/// (§16.4 "Procedure duration", tables "Numeric parameters" and "Beta
/// network"), taken from where each period is defined.
class ModerationRetention {
  /// "a case, its case heads, its votes and its closure leave … 30 days
  /// (beta 12 minutes) after the closure"; the other kinds of the part
  /// "each from its own end" — `ConsequencePeriods.closedRetentionMinutes`.
  final int closedMinutes;

  /// The procedural deadline (30 days, beta 1 hour): a closure "without
  /// result" after the deadline counts only from the case's age plus it
  /// (`closureEffective`) — `JuryPeriods.procedureDeadlineMinutes`.
  final int deadlineMinutes;

  /// "a temp-hide object … 30 days after the end of [its] window": the
  /// window (14 days, beta 6 minutes) and the retention after it (30 days,
  /// beta 1 hour) — `CsamPeriods`.
  final int tempHideWindowMinutes;
  final int tempHideRetentionMinutes;

  /// "a … consumption object 30 days after the end of [its] window": the
  /// reporting bond (7 days, beta 2 minutes) — `ReportRules.bond`.
  final int bondMinutes;

  /// Ages count in minutes (beta) or whole UTC days (live) — §16.0 "The
  /// attestation".
  final bool inMinutes;

  /// Validity and grace period of a registration (§16.5 "lapses only when no
  /// renewal is attested within the 90-day grace period after day 365") —
  /// [RegistrationAges]; the store judges a late renewal by them
  /// ([ModerationStore.registrationLineageOf]).
  final RegistrationAges registration;

  const ModerationRetention({
    required this.closedMinutes,
    required this.deadlineMinutes,
    required this.tempHideWindowMinutes,
    required this.tempHideRetentionMinutes,
    required this.bondMinutes,
    required this.inMinutes,
    required this.registration,
  });

  factory ModerationRetention.forNetwork(NetworkChannel network) {
    final c = CsamPeriods.forNetwork(network);
    return ModerationRetention(
      closedMinutes: ConsequencePeriods.forNetwork(network).closedRetentionMinutes,
      deadlineMinutes: JuryPeriods.forNetwork(network).procedureDeadlineMinutes,
      tempHideWindowMinutes: c.tempHideMinutes,
      tempHideRetentionMinutes: c.tempHideRetentionMinutes,
      bondMinutes: ReportRules.forNetwork(network).bond.inMinutes,
      inMinutes: RegistrationAges.forNetwork(network).ageInMinutes,
      registration: RegistrationAges.forNetwork(network),
    );
  }

  static ModerationRetention get active =>
      ModerationRetention.forNetwork(activeNetworkChannel);

  /// The minute an age counts from: the minute itself in the beta network,
  /// the start of its UTC day in the live network.
  int startOf(int minute) =>
      inMinutes ? minute : minute - minute % Duration.minutesPerDay;
}

/// What a device keeps of a jury verdict it checked whole against its case:
/// the case leaves after its retention, the verdict stays (§16.4 "Procedure
/// duration": "verdicts and tombstones stay"). Kept in the row of the held
/// verdict and gone with it.
class CheckedFacts {
  /// Hex: the record IDs drawn in any round, the evidence posts and the
  /// carried reports of the case.
  final Set<String> drawn, evidence, reports;

  /// The minute the procedure counts from, learned when the case leaves
  /// this device; `null` while the case is held, or never learned.
  int? caseStart;

  /// The texts of the channel's directory entry the badge compares: the
  /// minute each counts from and its key ([entryTextKey]). -1 stands for the
  /// text the case carries, placed at the start of the procedure.
  final List<({int minute, String text})> texts;

  CheckedFacts(
      this.drawn, this.evidence, this.reports, this.caseStart, this.texts);

  Map<String, dynamic> toJson() => {
        'j': drawn.toList(),
        'e': evidence.toList(),
        'r': reports.toList(),
        if (caseStart != null) 's': caseStart,
        't': [
          for (final t in texts) [t.minute, t.text],
        ],
      };

  static CheckedFacts? read(Object? x) {
    if (x is! Map) return null;
    Set<String> set(String k) =>
        {...(x[k] as List? ?? const []).whereType<String>()};
    return CheckedFacts(
        set('j'), set('e'), set('r'), (x['s'] as num?)?.toInt(), [
      for (final t in x['t'] as List? ?? const [])
        if (t case [final num m, final String s]) (minute: m.toInt(), text: s),
    ]);
  }
}

/// What a held object means for the replacement rules and the retention,
/// read once from its body (`null`/empty where it does not apply).
class _Fate {
  /// Replacement slot (§16.5 "per pseudonym … only the highest generation",
  /// §16.3 "replaces a held entry of a `channelId` only by one with a
  /// higher counter") and the object's rank in it.
  final String? slot;
  final int rank;

  /// The procedure (SHA-256 hex of its round-0 case, the `caseId` of votes,
  /// verdicts and closures) the object belongs to and leaves with: a case,
  /// a case head of round 0, a vote, a closure, a plausibility case.
  final String? member;

  /// A case head of a later round: the case hash it names, mapped to its
  /// procedure by a held case ([rounds]) or by [loose].
  final String? roundHash;

  /// A case or plausibility case: the hashes of all its rounds.
  final List<String> rounds;

  /// Channel, category and selection period — how a case head of a later
  /// round finds its procedure on a device that does not hold the case
  /// (a phone): through the verdict or closure of the same three.
  final String? loose;

  /// The age of this object is the start of its procedure (a case, a case
  /// head of round 0, a plausibility case).
  final bool start;

  /// The procedure this object ends: a verdict or plausibility verdict
  /// ([verdictEnd]) or a closure.
  final String? ends;
  final bool verdictEnd;

  /// The end counts only from the case's age plus the procedural deadline:
  /// a closure of form 1 and a "plausible" without votes.
  final bool guarded;

  /// Kinds that leave by their own window: minutes after their age.
  final int? window;

  /// A case only: the procedure two placements share (channel, category and
  /// report set, `CaseFile.sameProcedureAs`), its selection period and the
  /// SHA-256 (hex) of its reports.
  final String? procedure;
  final int day;
  final Set<String> reports;

  const _Fate({
    this.procedure,
    this.day = 0,
    this.reports = const {},
    this.slot,
    this.rank = 0,
    this.member,
    this.roundHash,
    this.rounds = const [],
    this.loose,
    this.start = false,
    this.ends,
    this.verdictEnd = false,
    this.guarded = false,
    this.window,
  });

  static const _Fate none = _Fate();
}

String _looseOf(Uint8List channelId, int category, int day) =>
    '${bytesToHex(channelId)}|$category|$day';

/// Reads [o] once. Bodies that do not parse have no fate (they passed a
/// check the wiring set; a check is the kind's, this is only bookkeeping).
_Fate _fateOf(ModerationObject o, ModerationRetention r) {
  try {
    final body = o.body;
    switch (o.kind) {
      case ModerationKind.registration:
        final g = Registration.parse(body);
        return g == null
            ? _Fate.none
            : _Fate(slot: 'r:${bytesToHex(g.pseudonym)}', rank: g.generation);
      case ModerationKind.directoryEntry:
        final e = DirectoryEntry.parse(body);
        return e == null
            ? _Fate.none
            : _Fate(slot: 'd:${e.channelIdHex}', rank: e.counter);
      case ModerationKind.caseFile:
        final c = CaseFile.parse(body);
        if (c == null) return _Fate.none;
        return _Fate(
            member: bytesToHex(c.roundZeroHash),
            rounds: [
              for (var i = 0; i < c.rounds.length; i++)
                bytesToHex(c.hashOfRound(i)),
            ],
            start: true,
            procedure: '${bytesToHex(c.channelId)}|${c.category}|'
                '${(c.reportHashes.toList()..sort()).join(',')}',
            day: c.day,
            reports: c.reportHashes);
      case ModerationKind.caseHead:
        final h = CaseHead.parse(body);
        if (h == null) return _Fate.none;
        final hash = bytesToHex(h.caseHash);
        return h.juryRound == 0
            ? _Fate(member: hash, start: true)
            : _Fate(
                roundHash: hash, loose: _looseOf(h.channelId, h.category, h.day));
      case ModerationKind.vote:
        final v = JuryVote.parse(body);
        return v == null ? _Fate.none : _Fate(member: bytesToHex(v.caseId));
      case ModerationKind.verdict:
        final v = Verdict.parse(body);
        return v == null
            ? _Fate.none
            : _Fate(
                ends: bytesToHex(v.caseId),
                verdictEnd: true,
                loose: _looseOf(v.channelId, v.category, v.day));
      case ModerationKind.closure:
        final c = Closure.parse(body);
        if (c == null) return _Fate.none;
        final id = bytesToHex(c.caseId);
        return _Fate(
            member: id,
            ends: id,
            guarded: !c.proven,
            loose: _looseOf(c.channelId, c.category, c.day));
      case ModerationKind.consumption:
        return _Fate(window: r.bondMinutes + r.closedMinutes);
      case ModerationKind.csam:
        if (body.length < 2) return _Fate.none;
        switch (CsamObjectType.of(body[1])) {
          case CsamObjectType.tempHide:
            return CsamQuorumObject.parse(body) == null
                ? _Fate.none
                : _Fate(
                    window: r.tempHideWindowMinutes + r.tempHideRetentionMinutes);
          case CsamObjectType.plausibilityCase:
            final c = PlausibilityCase.parse(body);
            return c == null
                ? _Fate.none
                : _Fate(member: bytesToHex(c.roundZeroHash), start: true);
          case CsamObjectType.plausibilityVerdict:
            final v = PlausibilityVerdictObject.parse(body);
            return v == null
                ? _Fate.none
                : _Fate(
                    ends: bytesToHex(v.caseId),
                    verdictEnd: true,
                    guarded: !v.fabricated && v.votes.isEmpty);
          // The appeal goes "with [its] procedure" and the quorum proof
          // stays (§16.4 "Procedure duration"); the appeal is kept until
          // the owner's question in report S444-P32-BAU-K2 is answered.
          case _:
            return _Fate.none;
        }
      // Kept: verdicts end their procedure but stay; tombstones stay; the
      // objection is kept until the owner's question (report
      // S444-P32-BAU-K2) is answered; reports and resolution objects follow
      // the trimming of their part (§16.4 "Eviction protection").
      default:
        return _Fate.none;
    }
  } catch (_) {
    return _Fate.none;
  }
}

/// What a held object or one in transit carries beside its frame (§16.0
/// "The attestation", S443 B11).
class _Marks {
  /// The attestations it keeps ([attestationsKept]), earliest first.
  List<DurableAttestation> attestations;

  /// `true`: known only from the cover stream (fetched once more while two
  /// witness keys are missing) — taken from it, or built on this device and
  /// released into it as an own registration or report
  /// ([ModerationStore.releasedToCover]; nothing comes back, S452 HR-1);
  /// `false`: met on a fetch or a deposit that brought an attestation under
  /// another witness key, or met before it came from the cover stream;
  /// `null`: neither yet. A further fetch that brings no attestation under
  /// another witness key leaves it `true` (§16.0 "From the cover stream",
  /// D-149: "is not spent").
  bool? coverOnly;

  /// The namers (`address:port`) asked for a further fetch while
  /// [coverOnly] — none of them is asked again unless [built] (§16.0: "only
  /// the node that built the object may ask the same node again").
  Set<String> asked;

  /// Built on this device (`ModerationStore.offer(own: true)`): it attests
  /// it itself unless it is a vote, never attests it if it is a vote, and
  /// may ask the same namer again (§16.0 "Its own", D-149).
  bool built;

  /// Fetched by naming ([coverOnly] `false`) and its one further fetch
  /// brought an attestation: spent — not fetched again (§16.0 "From the
  /// cover stream": "once per object", S467 E-69).
  bool spent;

  /// For an object in transit: the minute this phone took it (its own
  /// attestation names it); a held one names its acceptance minute.
  int? minute;

  _Marks([this.attestations = const [], this.coverOnly, Set<String>? asked,
      this.built = false, this.spent = false])
      : asked = asked ?? <String>{};
}

/// What the other objects of a held own registration's generation named that
/// own devices deposited beside it (§16.5): the languages of all of them, a
/// switch only where every one carried it.
typedef RegistrationSibling = ({
  List<String> languages,
  bool over18,
  bool juryOptIn,
});

class _Held {
  final ModerationObject object;
  final String hashHex;

  /// When this node accepted it (minutes); the age its identifier names
  /// only while fewer than two witness keys attested it — after that the
  /// object's age counts from the earliest of those two (§16.0 "The
  /// attestation", [ModerationStore.identifiers]).
  final int acceptedMinutes;

  /// The first-acceptance day (days since 1970) — the trimming order; moved
  /// earlier by the anchor ([attestedMinute], B11).
  int firstAcceptanceDay;

  final _Marks marks;

  /// Read once from the body ([ModerationStore._fate]).
  _Fate? fate;

  /// What it carries outside its signed part (S444 K2b): the generation 0
  /// of a renewal, the first entry of a renewed entry's name; `null` when
  /// it carries nothing.
  _Carried? carried;

  /// A registration that replaced a held predecessor (§16.5 "lapses only
  /// when no renewal is attested within the 90-day grace period after day
  /// 365"): the minute the predecessor's validity year counted from; `null`
  /// when this holder held no predecessor.
  int? priorRenewedAtMinute;

  /// A registration whose lineage had lapsed already before its predecessor
  /// was replaced: the minute the validity year that lapsed counted from,
  /// passed on from renewal to renewal until a registration anew; `null`
  /// otherwise.
  int? lapsedFromMinute;

  /// A verdict, a closure with proof or a plausibility verdict with votes:
  /// checked whole against its case on this device
  /// ([ModerationStore.markChecked]).
  bool checked = false;

  /// What a checked jury verdict keeps of its case; `null` for every other
  /// object.
  CheckedFacts? facts;

  /// A case or a plausibility case: the state of the rules under which the
  /// check of the stock passed it ([ModerationStore.caseRulesOf]); 0: none.
  int caseRules = 0;

  /// A temp-hide object or quorum proof: it was valid here once
  /// ([ModerationStore.markQuorumSeen]).
  bool quorumSeen = false;

  /// An own registration: what own devices deposited beside it in the same
  /// generation ([ModerationStore.registrationSiblingOf]).
  RegistrationSibling? sibling;

  _Held(this.object, this.hashHex, this.acceptedMinutes, this.firstAcceptanceDay,
      [_Marks? marks])
      : marks = marks ?? _Marks();
}

/// The object a held one carries outside its signed part, with its kept
/// attestations — checked against the held one when it was taken
/// ([ModerationStore._carriedFor]).
class _Carried {
  final ModerationObject object;
  final List<DurableAttestation> attestations;

  _Carried(this.object, this.attestations);

  String get hashHex => bytesToHex(object.hash);

  /// The minute its age counts from, or `null`.
  int? get sinceMinute => attestedMinute(attestations);

  /// The appendix bytes: an attestation envelope without an appendix of
  /// its own (`attestationEnvelope`).
  Uint8List get appendix => attestationEnvelope(attestations, object.bytes);
}

/// An entry of the not-held set (owner E-10 a).
class _NotHeld {
  /// When it entered (minutes) — the oldest leave first.
  final int minutes;

  /// The kind byte of its identifier — the rule is asked again with it.
  final int kindSize;

  /// The object's languages when it was fetched and found to be of another
  /// language; `null` when its identifier alone decided (kind, not drawn).
  final Set<String>? languages;

  /// Hex of what the object waits for (its check said "not held",
  /// [ModerationCheckResult.awaiting]); while set, the identifier is not
  /// fetched again — on a desktop too — until [ModerationStore
  /// .releaseAwaiting] names it. An empty string: waits, for nothing named.
  final String? awaiting;

  _NotHeld(this.minutes, this.kindSize, this.languages, [this.awaiting]);
}

class ModerationStore
    implements DurableAttesting, DurableAppendix, DurableOwnLacking {
  /// The rejected set per channel (§16.0: "at most 100,000 identifiers per
  /// channel (2 MB); when it is full the oldest leave it").
  static const int kRejectedAtMost = 100000;

  /// The not-held set of a phone (owner E-10 a: "16 B je Kennung,
  /// ≤ 100 000"); when it is full the oldest leave it.
  static const int kNotHeldAtMost = 100000;

  /// The spent reports remembered beyond their case ([markSpent]); more than
  /// the part of the budget for reports can hold.
  static const int kSpentAtMost = 20000;

  final EncryptedStore? _db;

  /// A phone: the holding rule of O-11 a / O-19 a.
  final bool phone;
  final DateTime Function() _now;
  final CLogger _log;
  final Map<ModerationBudget, int> _limits;

  /// The language the app shows, read when needed (the device setting the
  /// user chose, else the system's — `SystemChannelHub.forDevice`).
  final String? Function()? _readAppLanguage;

  final Map<String, _Held> _held = {};
  final Map<ModerationBudget, int> _bytes = {};
  final Map<ModerationBudget, int> _trimmed = {};
  final Map<String, int> _rejected = {};
  final Map<String, _NotHeld> _notHeld = {};

  /// SHA-256 (hex) of a spent report → when it was remembered (minutes),
  /// oldest first.
  final Map<String, int> _spent = {};

  /// The periods of the retention (§16.4 "Procedure duration").
  final ModerationRetention _retention;

  /// Replacement slot → hash of the held object in it (§16.3, §16.5).
  final Map<String, String> _slots = {};

  /// Hash of a carried object → hash of the held object carrying it.
  final Map<String, String> _carriedBy = {};

  /// A phone's transit (E-24); empty on a desktop.
  final ModerationTransit _transit;

  /// The attestations of objects in transit, for their 24 h; kept in the
  /// row of the transit ([_persistMarks]).
  final Map<String, _Marks> _transitMarks = {};

  /// This device's witness secret key, once read or drawn (§16.0).
  Uint8List? _witness;

  /// For a case (§16.4 "Verifiability of the selection", building block
  /// B5): the candidate root the case carries and this holder's own Merkle
  /// root of the candidate registrations of the case's language and
  /// selection period. `null` (the default, until B5 hooks it in): a case is
  /// attested without a root, like every other object.
  ({Uint8List carried, Uint8List own})? Function(ModerationObject o)
      caseRoots = (_) => null;
  final Map<int, ModerationAgedCheck> _checks = {};

  /// The kinds whose check depends on the age ([setAgedCheck]).
  final Set<int> _aged = {};
  Set<String> _languages = const {};

  /// Whether this device is drawn for the case named by [id] — answered by
  /// the juror pull (§16.4 "Pull instead of push"; B5/B6). Until then no
  /// device is drawn, and a phone holds no full case.
  bool Function(DurableId id) pulled = (_) => false;

  /// On a phone, the juror pull's check of a fetched case before it is
  /// kept (B6 question 4, owner S444 E-15 B; `JurorPull.admit`): asked once
  /// the kind's check passed. `null`: kept. A reason: the case is not this
  /// device's after all — not the one its head names, or no pseudonym of
  /// this device in the ring of its round — and goes into the not-held set
  /// (a desktop holds the same valid case, so the roots stay equal), never
  /// into the part of the budget that does not give way (§16.4 "there is no
  /// flooding eviction"). Unset, a pulled case is kept as before.
  String? Function(ModerationObject o) pulledCheck = (_) => null;

  /// Whether a role pseudonym is one of this device's identities' (§16.5;
  /// `ChannelModerationService` sets it). Unset, every registration counts
  /// as another person's.
  bool Function(Uint8List pseudonym)? ownPseudonym;

  /// [budgetsForTests] replaces the part sizes — only so that a smoke can
  /// fill a part without megabytes. [retention]: the periods of the
  /// network ([ModerationRetention.active] when not given).
  ModerationStore({
    EncryptedStore? store,
    this.phone = false,
    DateTime Function()? clock,
    String? profileDir,
    String? Function()? appLanguage,
    Map<ModerationBudget, int>? budgetsForTests,
    ModerationRetention? retention,
  })  : _db = store,
        _now = clock ?? DateTime.now,
        _readAppLanguage = appLanguage,
        _retention = retention ?? ModerationRetention.active,
        _limits = {
          for (final b in ModerationBudget.values)
            b: budgetsForTests?[b] ?? b.bytes,
        },
        _log = CLogger.get('moderation', profileDir: profileDir),
        _transit = ModerationTransit(
            store, CLogger.get('moderation', profileDir: profileDir));

  // ── Hooks of the later building blocks ──────────────────────────────

  /// Hooks in the check of [kind]; from now on objects of that kind can be
  /// held. A second call replaces the first. The check of a language-bound
  /// kind ([ModerationKind.languageBound]) names the object's languages
  /// ([ModerationCheckResult.languages]): registration (B2), directory
  /// entry (B3), case head (B5), verdict, closure, tombstone (B8).
  void setCheck(int kind, ModerationCheck check) {
    if (!ModerationKind.known(kind)) throw ArgumentError('kind $kind');
    _checks[kind] = (body, _) => check(body);
    _aged.remove(kind);
  }

  /// [setCheck] for a check that depends on the object's age
  /// ([ModerationAgedCheck]; the directory entry, owner S444 E-13, gap 30a
  /// F-5: the owner's registration counts as it stood at the entry's age).
  /// Asked on admission without an age and again for a held object each
  /// time its attested minute is set or moves earlier ([meet]): refused
  /// then → rejected, not held then → the not-held set.
  void setAgedCheck(int kind, ModerationAgedCheck check) {
    if (!ModerationKind.known(kind)) throw ArgumentError('kind $kind');
    _checks[kind] = check;
    _aged.add(kind);
  }

  bool hasCheck(int kind) => _checks.containsKey(kind);

  /// The languages of this device's registration (B2 sets them). Empty: no
  /// registration — the app language stands in ([holdLanguages]).
  Set<String> get languages => _languages;
  set languages(Set<String> value) =>
      _languages = Set.unmodifiable({for (final l in value) l.toLowerCase()});

  /// "Seine Sprachen" (owner E-15 O-11 a): the languages of the
  /// registration, without one the app language; empty when neither is
  /// known.
  Set<String> get holdLanguages {
    if (_languages.isNotEmpty) return _languages;
    final app = moderationLanguageOf(_readAppLanguage?.call());
    return app == null ? const {} : {app};
  }

  bool _ofHeldLanguage(Set<String> objectLanguages) {
    final mine = holdLanguages;
    return objectLanguages.any(mine.contains);
  }

  // ── Queries ─────────────────────────────────────────────────────────

  int get _nowMinutes =>
      _now().toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute;
  int get _today => _nowMinutes ~/ (24 * 60);

  bool isHeld(Uint8List hash) => _held.containsKey(bytesToHex(hash));
  bool isRejected(Uint8List hash) => _rejected.containsKey(bytesToHex(hash));

  /// In the not-held set (E-10 a) — whether or not the rule holds it now.
  bool isNotHeld(Uint8List hash) {
    _sweep();
    return _notHeld.containsKey(bytesToHex(hash));
  }

  /// Carried in transit by this phone (E-24), younger than 24 h.
  bool isInTransit(Uint8List hash) {
    _sweep();
    return _transit.contains(bytesToHex(hash));
  }

  /// Held, rejected, in transit, or not held and still not this device's
  /// to hold: the transport does not fetch it. A not-held identifier the
  /// rule holds now (drawn, languages changed) is unknown again and gets
  /// fetched.
  bool knows(Uint8List hash) {
    _sweep();
    final h = bytesToHex(hash);
    if (_held.containsKey(h) || _rejected.containsKey(h)) return true;
    if (_transit.contains(h)) return true;
    final n = _notHeld[h];
    return n != null && _stillNotHeld(h, n);
  }

  /// Asks the holding rule only — never the transit: an identifier that
  /// left the transit stays not held (E-24 "danach ‚nicht gehalten‘").
  bool _stillNotHeld(String hashHex, _NotHeld n) {
    if (n.awaiting != null) return true;
    final langs = n.languages;
    // A desktop holds every language; it has a language entry only from a
    // released wait ([releaseAwaiting]).
    if (langs != null) return phone && !_ofHeldLanguage(langs);
    return !_holds(
        DurableId(kChannelModeration, 0, n.kindSize, hexToBytes(hashHex)));
  }

  /// The frame for handing out (`0x93`) — held or in transit — or `null`.
  Uint8List? objectOf(Uint8List hash) {
    _sweep();
    final h = bytesToHex(hash);
    return _held[h]?.object.bytes ?? _transit[h]?.object.bytes;
  }

  /// The objects held here of [kind] (not those in transit) — what a
  /// building block re-derives its memory from after a start, without a
  /// storage area of its own (B6 question 5: `JurorPull.restore`).
  List<ModerationObject> heldOf(int kind) => [
        for (final h in _held.values)
          if (h.object.kind == kind) h.object,
      ];

  int get heldCount => _held.length;
  int get rejectedCount => _rejected.length;
  int get notHeldCount {
    _sweep();
    return _notHeld.length;
  }

  int get inTransitCount {
    _sweep();
    return _transit.length;
  }

  /// The objects this phone carries in transit (E-24), youngest first, with
  /// their age in minutes; [kind] keeps only that kind. The source of
  /// third-party objects for bundling (§16.5 "Feed-in" (3), building block
  /// B10); also what [identifiers] names beside the held ones.
  List<({ModerationObject object, int ageMinutes})> inTransit({int? kind}) {
    _sweep();
    final now = _nowMinutes;
    final list = [
      for (final e in _transit.entries)
        if (kind == null || e.object.kind == kind) e,
    ]..sort((a, b) {
        final c = b.originMinutes.compareTo(a.originMinutes);
        return c != 0 ? c : a.hashHex.compareTo(b.hashHex);
      });
    return [
      for (final e in list) (object: e.object, ageMinutes: e.ageMinutes(now)),
    ];
  }

  /// Moves what turned 24 h old out of the transit into the not-held set
  /// (E-24, E-10 a). No clock: every access asks first.
  void _sweep() {
    for (final e in _transit.expire(_nowMinutes)) {
      _countTransit(e.object, -1);
      _transitMarks.remove(e.hashHex);
      _notHeldAdd(e.hashHex, e.object.kindSize, null);
    }
  }

  /// Bytes in [b], held and in transit (§16.0 "Holders": "each within the
  /// part of the budget it draws on").
  int bytesIn(ModerationBudget b) => _bytes[b] ?? 0;
  int limitOf(ModerationBudget b) => _limits[b]!;

  ModerationBudgetState budgetState(ModerationBudget b) {
    _sweep();
    int? newest;
    for (final h in _held.values) {
      if (h.object.budget != b) continue;
      if (newest == null || h.firstAcceptanceDay > newest) {
        newest = h.firstAcceptanceDay;
      }
    }
    var transitBytes = 0;
    for (final e in _transit.entries) {
      if (e.object.budget != b) continue;
      transitBytes += e.object.bytes.length;
      final day = _transitDay(e);
      if (newest == null || day > newest) newest = day;
    }
    return ModerationBudgetState(bytesIn(b), limitOf(b), _trimmed[b] ?? 0, newest,
        transitBytes: transitBytes);
  }

  /// The first-acceptance day of an object in transit, as a held one has
  /// it (§21.1 priority 3 "newest-first by age"): the day this phone took
  /// it, moved earlier by its attested minute (§16.0 "The attestation").
  int _transitDay(ModerationTransitEntry e) {
    final taken = e.takenMinutes ~/ Duration.minutesPerDay;
    final since =
        attestedMinute(_transitMarks[e.hashHex]?.attestations ?? const []);
    if (since == null) return taken;
    final day = since ~/ Duration.minutesPerDay;
    return day < taken ? day : taken;
  }

  /// [o] enters ([sign] 1) or leaves ([sign] -1) the transit: its bytes
  /// count in its part beside the held ones.
  void _countTransit(ModerationObject o, int sign) {
    final b = o.budget;
    _bytes[b] = bytesIn(b) + sign * o.bytes.length;
  }

  /// Takes [hashHex] out of the transit, and its bytes out of its part.
  void _transitDrop(String hashHex) {
    final e = _transit.remove(hashHex);
    if (e != null) _countTransit(e.object, -1);
  }

  /// Whether this device would keep an object named [id] — by channel and
  /// kind byte alone, BEFORE fetching it (§16.0; mycelium
  /// `DurableKindFilter`). A phone fetches the language-bound kinds (the
  /// language is inside), a full case only when drawn for it, and others'
  /// reports, votes and consumption objects while the identifier states an
  /// age below 24 h (the transit, E-24). Asks only.
  bool wouldKeep(DurableId id) => _holds(id) || _carries(id);

  /// The holding rule alone, by channel and kind byte.
  bool _holds(DurableId id) {
    if (id.channel != kChannelModeration) return false;
    final kind = moderationKindOf(id.kindSize);
    if (!ModerationKind.known(kind) || !_checks.containsKey(kind)) return false;
    return _notByIdentifier(kind, id) == null;
  }

  /// Whether a phone would carry [id] in transit (E-24): a kind it holds
  /// only its own, with a check, younger than 24 h by the age it states.
  bool _carries(DurableId id) {
    if (!phone || id.channel != kChannelModeration) return false;
    final kind = moderationKindOf(id.kindSize);
    return ModerationTransit.carries(kind) &&
        _checks.containsKey(kind) &&
        id.ageHours < kCoverAgeHours;
  }

  /// [wouldKeep] for an identifier a neighbour named, the moment before
  /// fetching (the transport's kind filter): on a phone an identifier the
  /// holding rule leaves to others goes into the not-held set (E-10 a), so
  /// the root counts it as a desktop's counts the object — unless it is
  /// young enough for the transit (E-24); then the age it states is
  /// remembered for the object. A kind without a check is not remembered —
  /// no device holds it yet.
  bool fetchNamed(DurableId id) {
    _sweep();
    if (_holds(id)) return true;
    if (_carries(id)) {
      _transit.named(bytesToHex(id.hash),
          ModerationTransit.originOf(_nowMinutes, id.ageHours));
      return true;
    }
    if (phone &&
        id.channel == kChannelModeration &&
        _checks.containsKey(moderationKindOf(id.kindSize))) {
      _notHeldAdd(bytesToHex(id.hash), id.kindSize, null);
    }
    return false;
  }

  /// On a phone: why the identifier alone says the object is not held here,
  /// or `null` (held, or the language decides after fetching).
  String? _notByIdentifier(int kind, DurableId id, {bool own = false}) {
    // Owner S442 E-20 N-5 a / N-6 a: a phone holds every object of its own,
    // whatever the kind (its own consumption object included).
    if (!phone || own || ModerationKind.languageBound(kind)) return null;
    return switch (kind) {
      ModerationKind.caseFile =>
        pulled(id) || _forVerdict.contains(bytesToHex(id.hash))
            ? null
            : 'case not drawn for this device',
      // §16.0 "Holders": of the reports, votes, … objections … a phone
      // holds only its own (S444 E-14 F-35 a; the transit carries no
      // objection). A language-bound kind returned above.
      ModerationKind.report ||
      ModerationKind.vote ||
      ModerationKind.objection ||
      ModerationKind.resolution =>
        own ? null : 'a phone holds only its own ${ModerationKind.name(kind)}s',
      _ => 'a phone holds no ${ModerationKind.name(kind)}',
    };
  }

  /// Identifiers held and — on a phone — carried in transit (E-24), newest
  /// first, with the object's age: a held one from the earliest of two
  /// attestations under different witness keys (§16.0 "An object's age
  /// counts from the minute of the earliest of k = 2 attestations"), before
  /// that since this node accepted it; one in transit since its identifier
  /// said it was new. [sinceHours] keeps only those at most so old. What
  /// the cover stream names (§5.5 rule 2), carries whole (`0x06`) and the
  /// answer at an edge lists (`0x96`).
  List<DurableId> identifiers({int? sinceHours}) {
    final now = _nowMinutes;
    final list = <(int, String, ModerationObject)>[
      for (final h in _held.values)
        (_heldAgeMinutes(h, now), h.hashHex, h.object),
      for (final t in inTransit())
        (t.ageMinutes, bytesToHex(t.object.hash), t.object),
    ]..sort((a, b) {
        final c = a.$1.compareTo(b.$1);
        return c != 0 ? c : a.$2.compareTo(b.$2);
      });
    return [
      for (final (age, _, object) in list)
        if (sinceHours == null || age ~/ 60 <= sinceHours)
          object.id(ageHours: age ~/ 60),
    ];
  }

  /// The age in minutes at [now] the identifier of the held [h] names
  /// ([identifiers]): from its attested minute, else from this node's
  /// acceptance; an attested minute ahead of [now] names 0.
  static int _heldAgeMinutes(_Held h, int now) {
    final age =
        now - (attestedMinute(h.marks.attestations) ?? h.acceptedMinutes);
    return age < 0 ? 0 : age;
  }

  /// S462 MA-1 measurement (report S462-RCA-MOD-AGE O-1): one line when an
  /// object this device built is released into the cover stream and when
  /// it gets its attested minute — the minute, the attestations it keeps and
  /// the age its identifier names. An event, never a clock.
  void _traceOwnAge(String hashHex, String event) {
    if (!traceOn) return;
    final held = _held[hashHex];
    if (held == null || !held.marks.built) return;
    final since = attestedMinute(held.marks.attestations);
    _log.trace('moderation: own ${hashHex.substring(0, 8)} '
        '${ModerationKind.name(held.object.kind)} $event attestations '
        '${held.marks.attestations.length} attested minute ${since ?? 'none'} '
        'accepted minute ${held.acceptedMinutes} names age '
        '${_heldAgeMinutes(held, _nowMinutes) ~/ 60}h');
  }

  /// The state root (§16.0; E-10 a): SHA-256 over the sorted 16-byte hashes
  /// of the identifiers held, in transit (E-24), rejected and not held;
  /// channel, age and kind do not enter.
  Uint8List stateRoot() {
    _sweep();
    // The question at an edge is an event for the retention (§16.4
    // "Procedure duration"; plan S444 §3: no clock).
    _retire();
    final all = <String>{
      ..._held.keys,
      ..._transit.keys,
      ..._rejected.keys,
      ..._notHeld.keys,
    }.toList()
      ..sort();
    final b = BytesBuilder(copy: false);
    for (final h in all) {
      b.add(hexToBytes(h));
    }
    return SodiumFFI().sha256(b.toBytes());
  }

  // ── Attestations (§16.0 "The attestation", "The witness key"; B11) ──
  //
  // A holder attests what it accepts from a deposit (`0x99`) or takes from
  // the cover stream; a fetch brings the attestations the handing node
  // keeps. Every object keeps only those `attestationsKept` asks for — the
  // earliest two under different witness keys, for a case also two naming
  // the root it carries — and the holder adds its own only while one is
  // missing. Its age counts from `attestedMinute`.

  /// This device's witness secret key: in the device database drawn once and
  /// kept there (`DeviceStore.witnessSecretKey`); without one, drawn once
  /// for this store.
  Uint8List get _witnessKey => _witness ??= switch (_db) {
        final DeviceStore d => d.witnessSecretKey(drawWitnessSecretKey),
        _ => drawWitnessSecretKey(),
      };

  /// The witness public key of this device.
  Uint8List get witnessPublicKey => witnessPublicOf(_witnessKey);

  /// Frame, marks and own acceptance minute of a held object or one in
  /// transit, or `null`.
  (ModerationObject, _Marks, int)? _attestable(String hashHex) {
    final held = _held[hashHex];
    if (held != null) return (held.object, held.marks, held.acceptedMinutes);
    final t = _transit[hashHex];
    if (t == null) return null;
    final m = _transitMarks.putIfAbsent(
        hashHex, () => _Marks()..minute = t.takenMinutes);
    return (t.object, m, m.minute ?? t.takenMinutes);
  }

  _Marks? _marksAt(String hashHex) =>
      _held[hashHex]?.marks ??
      (_transit.contains(hashHex) ? _transitMarks[hashHex] : null);

  /// The root a case carries (B5's [caseRoots]); `null` for every other kind.
  Uint8List? _carriedRoot(ModerationObject o) =>
      o.kind == ModerationKind.caseFile ? caseRoots(o)?.carried : null;

  /// Keeps of [all] what §16.0 asks for; the anchor may move the
  /// first-acceptance day earlier (§21.1 trims by it). Whether it changed.
  bool _keep(String hashHex, ModerationObject o, _Marks m,
      Iterable<DurableAttestation> all) {
    final kept = attestationsKept(all, root: _carriedRoot(o));
    if (kept.length == m.attestations.length &&
        Iterable<int>.generate(kept.length)
            .every((i) => kept[i] == m.attestations[i])) {
      return false;
    }
    m.attestations = List.unmodifiable(kept);
    final since = attestedMinute(kept);
    final held = _held[hashHex];
    if (held != null && since != null) {
      final day = since ~/ Duration.minutesPerDay;
      if (day < held.firstAcceptanceDay) held.firstAcceptanceDay = day;
    }
    return true;
  }

  void _persistMarks(String hashHex) {
    final held = _held[hashHex];
    if (held != null) {
      _persistHeld(held);
      return;
    }
    // §16.0 "Holders": carried "as if it held them" — a restart keeps the
    // age.
    final m = _transitMarks[hashHex];
    if (m != null) _transit.mark(hashHex, _marksRow(m));
  }

  @override
  List<DurableAttestation> attestationsOf(DurableId id) {
    _sweep();
    return _marksAt(bytesToHex(id.hash))?.attestations ?? const [];
  }

  /// The minute the age of the object [hash] counts from — the earliest of
  /// two attestations under different witness keys — or `null` (fewer).
  int? attestedMinuteOf(Uint8List hash) {
    final m = _marksAt(bytesToHex(hash));
    return m == null ? null : attestedMinute(m.attestations);
  }

  @override
  void meet(DurableId id, List<DurableAttestation> attestations) {
    _sweep();
    final h = bytesToHex(id.hash);
    final a = _attestable(h);
    if (a == null) return;
    final (o, m, _) = a;
    final sha = SodiumFFI().sha256(o.bytes);
    // §16.0: the root stands in the attestation of a case and of nothing
    // else; a form that does not fit the kind is refused.
    final rooted = o.kind == ModerationKind.caseFile && caseRoots(o) != null;
    final valid = [
      for (final x in attestations)
        if (x.isFor(sha) &&
            (x.root != null) == rooted &&
            x.verify())
          x,
    ];
    if (valid.length < attestations.length) {
      _log.debug('moderation: ${h.substring(0, 8)} '
          '${attestations.length - valid.length} attestation(s) refused');
    }
    // §16.0 "From the cover stream" (D-149): a further fetch that brings no
    // attestation under a witness key other than this device's own is not
    // spent — the object stays known only from the cover stream.
    final spent = m.coverOnly != true || _foreign(valid);
    final seen = m.coverOnly != false && spent;
    // S452 HR-1 measurement (S451 LX-5 point 1): one line per meeting —
    // how many attestations it brought and whether one is under another
    // witness key. Never draws the witness key: `?` while it is not loaded.
    if (traceOn) {
      final foreign = valid.isEmpty
          ? 'false'
          : _witness == null
              ? '?'
              : '${_foreign(valid)}';
      _log.trace('moderation: meet ${h.substring(0, 8)} '
          '${ModerationKind.name(o.kind)} brought ${attestations.length} '
          '(valid ${valid.length}, foreign key $foreign) built ${m.built} '
          'coverOnly before ${m.coverOnly} spent $spent');
    }
    // §16.0 "From the cover stream" (D-204): a further fetch of an object
    // fetched by naming is spent only once it brought an attestation under a
    // witness key the holder does not keep yet; one that brought none, or
    // only keys already kept, is not spent — the next namer not asked yet
    // is fetched from.
    final spentOnce = m.coverOnly == false &&
        !m.built &&
        !m.spent &&
        m.asked.isNotEmpty &&
        valid.any((a) => !m.attestations.any((b) => b.witnessKey == a.witnessKey));
    if (spentOnce) m.spent = true;
    if (spent) m.coverOnly = false;
    final before = attestedMinute(m.attestations);
    if (_keep(h, o, m, [...m.attestations, ...valid]) || seen || spentOnce) {
      _persistMarks(h);
    }
    // §16.0 (S467 E-18): the namers asked stay asked until the object has
    // its age — otherwise every naming of an object without an age would
    // fetch it again from the same node.
    if (attestedMinute(m.attestations) != null && m.asked.isNotEmpty) {
      m.asked.clear();
      _persistMarks(h);
    }
    if (traceOn && before == null && attestedMinute(m.attestations) != null) {
      _traceOwnAge(h, 'attested');
    }
    _recheckAged(h, before);
  }

  /// A held object whose check depends on the age ([setAgedCheck]) is
  /// asked again once its attested minute is set or moves earlier — the
  /// age it was decided at on admission was only the acceptance (S444 gap
  /// 30a F-5: "wirksam zum Alter des Eintrags"). Refused at its age → the
  /// rejected set; not decidable at its age → the not-held set, waiting.
  void _recheckAged(String hashHex, int? before) {
    final held = _held[hashHex];
    if (held == null || !_aged.contains(held.object.kind)) return;
    final since = attestedMinute(held.marks.attestations);
    if (since == null || since == before) return;
    final r = _checks[held.object.kind]!(held.object.body, since);
    if (r.valid) return;
    if (r.notHeld) {
      _drop(held);
      _notHeldAdd(hashHex, held.object.kindSize,
          r.languages.isEmpty ? null : r.languages,
          awaiting: bytesToHex(r.awaiting ?? Uint8List(0)));
      _log.debug('moderation: ${hashHex.substring(0, 8)} not held at its '
          'age: ${r.incomplete}');
      return;
    }
    _evict(held, '${r.refusal} at its age');
  }

  @override
  DurableAttestation? attest(DurableId id, {bool fromCover = false}) {
    _sweep();
    final h = bytesToHex(id.hash);
    final a = _attestable(h);
    if (a == null) return null;
    final (o, m, minute) = a;
    // §16.0 "Its own": "It never attests its own vote: its witness key
    // would link the vote to the juror's registration" — neither when it
    // comes back through the cover stream nor on a deposit.
    if (m.built && o.kind == ModerationKind.vote) return null;
    final DurableAttestation mine;
    try {
      mine = DurableAttestation.sign(
          objectSha256: SodiumFFI().sha256(o.bytes),
          minute: minute,
          root: o.kind == ModerationKind.caseFile ? caseRoots(o)?.own : null,
          witnessSecretKey: _witnessKey);
    } catch (e) {
      _log.warn('moderation: ${h.substring(0, 8)} not attested: $e');
      return null;
    }
    var changed = false;
    if (fromCover && m.coverOnly == null) {
      m.coverOnly = true;
      changed = true;
    }
    final before = attestedMinute(m.attestations);
    if (attestationMissing(m.attestations, root: _carriedRoot(o))) {
      changed = _keep(h, o, m, [...m.attestations, mine]) || changed;
    }
    if (changed) _persistMarks(h);
    // S452 HR-1 measurement (S451 LX-5 point 2): one line per object and
    // change — whether this holder attested it, and from the cover stream.
    if (changed && traceOn) {
      _log.trace('moderation: attest ${h.substring(0, 8)} '
          '${ModerationKind.name(o.kind)} fromCover $fromCover built '
          '${m.built} coverOnly ${m.coverOnly} kept '
          '${m.attestations.length}');
    }
    if (traceOn && before == null && attestedMinute(m.attestations) != null) {
      _traceOwnAge(h, 'attested');
    }
    _recheckAged(h, before);
    return mine;
  }

  /// Whether [attestations] hold one under a witness key other than this
  /// device's own. Asked only for an object this device attested from the
  /// cover stream or built and released into it ([releasedToCover]), so its
  /// witness key is drawn already.
  bool _foreign(List<DurableAttestation> attestations) {
    if (attestations.isEmpty) return false;
    final own = bytesToHex(witnessPublicKey);
    return attestations.any((a) => a.witnessKey != own);
  }

  /// §16.0 "From the cover stream" (D-149, S467 E-18/E-19): a held object
  /// with fewer than two witness keys — known only from the cover stream
  /// (taken from it, or an own registration or report released into it,
  /// [releasedToCover]) or fetched from a node that kept fewer
  /// ([coverOnly] `false` after [meet]) — and, when [namer] is given,
  /// [namer] not asked for it yet, unless this device built the object.
  /// An object fetched by naming is fetched once more until a further fetch
  /// brought an attestation under a witness key not kept yet (§16.0, D-204;
  /// [_Marks.spent]). An object never met nor taken from the
  /// cover stream ([coverOnly] `null`, e.g. an own vote) is not fetched
  /// again.
  @override
  bool lacksAttestations(DurableId id, {String? namer}) {
    _sweep();
    final m = _marksAt(bytesToHex(id.hash));
    return m != null &&
        m.coverOnly != null &&
        attestedMinute(m.attestations) == null &&
        !(m.coverOnly == false && !m.built && m.spent) &&
        (namer == null || m.built || !m.asked.contains(namer));
  }

  /// A further fetch of [id] from [namer] begins. It is not spent here:
  /// the age, or for an object fetched by naming a further fetch that
  /// brought an attestation, ends the lack ([meet]); [namer] is not asked
  /// for it again unless this device built it.
  @override
  void refetching(DurableId id, {String? namer}) {
    final h = bytesToHex(id.hash);
    final m = _marksAt(h);
    if (m == null || namer == null || attestedMinute(m.attestations) != null) {
      return;
    }
    if (m.asked.add(namer)) _persistMarks(h);
  }

  /// §16.0 "From the cover stream" (S459 AW-1 a, E-23): the held objects
  /// this device built that still lack an attestation under another witness
  /// key while known only from the cover stream ([releasedToCover]) — the
  /// edge fetches each once more from a neighbour that answers "same"
  /// (`durable_questions.dart`). Only the kinds its builder attests
  /// ([attestsOwn], D-149): never a vote, and never a consumption object,
  /// also not one that came back whole through the cover stream (S472 N-2).
  @override
  List<DurableId> ownLacking(int channel) {
    if (channel != kChannelModeration) return const [];
    _sweep();
    return [
      for (final h in _held.values)
        if (h.marks.built &&
            h.marks.coverOnly == true &&
            attestsOwn(h.object.kind) &&
            attestedMinute(h.marks.attestations) == null)
          h.object.id(),
    ];
  }

  /// §16.0 "Its own" (D-149): this device built the object of [hashHex] —
  /// marked so, and a registration, a report or a case attested by itself
  /// before it is released; never a vote. Every other kind (a consumption
  /// object) the norm does not name and is left as it was.
  void _builtHere(String hashHex) {
    final held = _held[hashHex];
    if (held == null) return;
    if (!held.marks.built) {
      held.marks.built = true;
      _persistHeld(held);
    }
    if (attestsOwn(held.object.kind)) attest(held.object.id());
  }

  /// §16.0 "From the cover stream", "Its own" (D-149; S452 HR-1): an own
  /// registration or report released into the cover stream
  /// (`ModerationCover._release`) reaches others there, and nothing comes
  /// back — the cover stream has no way back, holders that fetch it from
  /// the builder do not attest it, and a report is fed in, never deposited
  /// (§16.5 "Feed-in"); a registration comes here only when it was handed in
  /// before registrations were deposited (D-212). Its builder therefore
  /// knows its attestations only
  /// as one that knows the object from the cover stream: it fetches it once
  /// more from the next node that names it, the same node again too, until
  /// an attestation under another witness key arrives ([meet]). Never a
  /// vote (its builder never attests it), a consumption object (not
  /// attested by its builder) or a case (deposited, `0x99`; never released
  /// into the cover stream). Only the local mark `'c'` changes.
  void releasedToCover(DurableId id) {
    final held = _held[bytesToHex(id.hash)];
    if (held == null || !held.marks.built) return;
    final kind = held.object.kind;
    if (kind != ModerationKind.registration && kind != ModerationKind.report) {
      return;
    }
    if (held.marks.coverOnly != null) return;
    held.marks.coverOnly = true;
    _persistHeld(held);
    _traceOwnAge(held.hashHex, 'released');
  }

  /// The kinds the device that built them attests itself (§16.0 "Its own":
  /// "a registration, a report or a case").
  static bool attestsOwn(int kind) =>
      kind == ModerationKind.registration ||
      kind == ModerationKind.report ||
      kind == ModerationKind.caseFile;

  // ── The appendix (§16.5, §16.3 "Name FCFS"; plan S444 K2b) ──────────

  @override
  Uint8List? appendixOf(DurableId id) => _held[bytesToHex(id.hash)]?.carried?.appendix;

  @override
  void appendixMet(DurableId id, Uint8List appendix) {
    final h = bytesToHex(id.hash);
    final held = _held[h];
    if (held == null) return;
    final e = attestationEnvelopeRead(appendix);
    final c = e == null || e.appendix != null
        ? null
        : _carriedFor(held, e.object, e.attestations);
    if (c == null) {
      _log.debug('moderation: ${h.substring(0, 8)} appendix refused');
      return;
    }
    if (_takeCarried(held, c)) _persistHeld(held);
  }

  /// The object [hash] carries outside its signed part, with the
  /// attestations kept of it, or `null`.
  ({ModerationObject object, List<DurableAttestation> attestations})? carriedOf(
      Uint8List hash) {
    final c = _held[bytesToHex(hash)]?.carried;
    return c == null ? null : (object: c.object, attestations: c.attestations);
  }

  /// The minute the age of [hash] counts from when a held object carries it
  /// (a generation 0, the first entry of a name) — the earliest of two
  /// attestations under different witness keys — or `null`.
  int? carriedAttestedMinuteOf(Uint8List hash) {
    final h = bytesToHex(hash);
    return _held[_carriedBy[h] ?? '']?.carried?.sinceMinute;
  }

  /// The held registration of [pseudonym] with its first generation and
  /// their attested minutes (§16.5 "Age from attestations", owner S444
  /// E-22), or `null` when none is held.
  RegistrationLineage? registrationLineageOf(Uint8List pseudonym) {
    final held = _held[_slots['r:${bytesToHex(pseudonym)}'] ?? ''];
    if (held == null) return null;
    final r = Registration.parse(held.object.body);
    if (r == null) return null;
    // The carried generation 0 was checked when it was taken (_carriedFor).
    final c = held.carried;
    return RegistrationLineage(r,
        currentMinute: attestedMinute(held.marks.attestations),
        carriedFirst: c == null ? null : Registration.parse(c.object.body),
        carriedFirstMinute: c?.sinceMinute,
        lapsedFromMinute: _lapsedFrom(held, r));
  }

  /// The minute a held registration counts as renewed at for the lapse
  /// rule: the earliest of two attestations under different witness keys
  /// (§16.0), else the minute this node accepted it — the minute it attests.
  static int _renewalMinute(_Held h) =>
      attestedMinute(h.marks.attestations) ?? h.acceptedMinutes;

  /// §16.5 "the registration lapses only when no renewal is attested within
  /// the 90-day grace period after day 365, and a pseudonym whose
  /// registration lapsed registers anew from age zero": the start of the
  /// validity year that lapsed in the lineage of held registration [h]
  /// ([r] its body) — passed on from its predecessor, or the predecessor's
  /// own year when [h] came too late after it
  /// ([RegistrationAges.renewedTooLate]) — or `null`. A first generation
  /// (generation 0, a registration anew) starts a lineage and never lapsed
  /// before.
  int? _lapsedFrom(_Held h, Registration r) {
    if (r.isFirst) return null;
    final inherited = h.lapsedFromMinute;
    if (inherited != null) return inherited;
    final prior = h.priorRenewedAtMinute;
    if (prior == null) return null;
    return _retention.registration.renewedTooLate(
            priorMinute: prior, renewalMinute: _renewalMinute(h))
        ? prior
        : null;
  }

  /// [h] replaces the held registration [replaced]: [h] keeps the start of
  /// [replaced]'s validity year and whether its lineage lapsed already
  /// ([_lapsedFrom]), both persisted with it. Whether anything changed.
  bool _notePredecessor(_Held h, _Held replaced) {
    final r = Registration.parse(replaced.object.body);
    if (r == null) return false;
    h.priorRenewedAtMinute = _renewalMinute(replaced);
    h.lapsedFromMinute = _lapsedFrom(replaced, r);
    return true;
  }

  /// [frame] with [attestations] as what [held] may carry, checked by its
  /// kind ([CarriedFirstGeneration.of], [CarriedNameOrigin.of]), or `null`.
  _Carried? _carriedFor(
      _Held held, Uint8List frame, Iterable<DurableAttestation> attestations) {
    final body = held.object.body;
    switch (held.object.kind) {
      case ModerationKind.registration:
        final r = Registration.parse(body);
        final c = r == null ? null : CarriedFirstGeneration.of(r, frame, attestations);
        return c == null ? null : _Carried(c.frame, c.attestations);
      case ModerationKind.directoryEntry:
        final e = DirectoryEntry.parse(body);
        final c = e == null ? null : CarriedNameOrigin.of(e, frame, attestations);
        return c == null ? null : _Carried(c.frame, c.attestations);
      default:
        return null;
    }
  }

  /// Takes [c] as what [held] carries: the same object adds its
  /// attestations to the kept ones (§16.0 keeps the earliest two under
  /// different witness keys); of two different ones the one with an age
  /// stays, then the earlier age, then the smaller hash — a function of the
  /// two alone, so holders that met both keep the same. Whether it changed.
  bool _takeCarried(_Held held, _Carried c) {
    final prior = held.carried;
    if (prior != null && prior.hashHex == c.hashHex) {
      final kept = attestationsKept([...prior.attestations, ...c.attestations]);
      if (kept.length == prior.attestations.length &&
          Iterable<int>.generate(kept.length)
              .every((i) => kept[i] == prior.attestations[i])) {
        return false;
      }
      held.carried = _Carried(prior.object, List.unmodifiable(kept));
      return true;
    }
    if (prior != null && !_carriedBefore(c, prior)) return false;
    if (prior != null) _carriedBy.remove(prior.hashHex);
    held.carried = c;
    _carriedBy[c.hashHex] = held.hashHex;
    return true;
  }

  static bool _carriedBefore(_Carried a, _Carried b) {
    // §16.5 "a pseudonym whose registration lapsed registers anew from age
    // zero" (S444 K5b): of two first generations of one pseudonym the later
    // stands — the lineage of the earlier one lapsed before it.
    final ga = _firstGenerationNumber(a), gb = _firstGenerationNumber(b);
    if (ga != gb) return ga > gb;
    final x = a.sinceMinute, y = b.sinceMinute;
    if (x != y) {
      if (x == null) return false;
      if (y == null) return true;
      return x < y;
    }
    return a.hashHex.compareTo(b.hashHex) < 0;
  }

  /// The generation of a carried registration (a first generation), 0 for
  /// any other carried object.
  static int _firstGenerationNumber(_Carried c) =>
      c.object.kind == ModerationKind.registration
          ? Registration.parse(c.object.body)?.generation ?? 0
          : 0;

  /// [h] replaces [replaced] in its slot: [h] carries what [replaced]
  /// gives — for a registration a generation 0 itself or the generation 0
  /// it carried; for a directory entry of the directly preceding counter
  /// (a gap may hide a name change) under the same name itself or the
  /// first entry it carried. The kind's check decides ([_carriedFor]).
  void _inherit(_Held h, _Held replaced) {
    if (h.object.kind == ModerationKind.directoryEntry &&
        _fate(replaced).rank + 1 != _fate(h).rank) {
      return;
    }
    final from = [
      ?replaced.carried,
      _Carried(replaced.object, replaced.marks.attestations),
    ];
    // §16.5: a renewal attested too late after its predecessor inherits no
    // age; the holder keeps what it needs to judge that (_lapsedFrom).
    var changed = h.object.kind == ModerationKind.registration &&
        _notePredecessor(h, replaced);
    for (final c in from) {
      final fit = _carriedFor(h, c.object.bytes, c.attestations);
      if (fit != null) changed = _takeCarried(h, fit) || changed;
    }
    if (changed) _persistHeld(h);
  }

  // ── Admission ───────────────────────────────────────────────────────

  /// A fetched, deposited or own object. [firstAcceptanceDay]: an earlier
  /// first-acceptance day evidenced elsewhere (the anchor, B11); a later
  /// one than today is taken as today. [own]: built on this device — a
  /// phone holds its own reports and votes (O-11 a); kept, it is attested
  /// by this device before it is released unless it is a vote (§16.0 "Its
  /// own", D-149, [_builtHere]) — every own object comes through here
  /// before it is named or deposited (`ModerationCover._release`).
  ModerationAdmission offer(Uint8List bytes,
      {int? firstAcceptanceDay, bool own = false}) {
    final a = _admit(bytes, firstAcceptanceDay: firstAcceptanceDay, own: own);
    if (own && a.kept) _builtHere(bytesToHex(objectHash(bytes)));
    return a;
  }

  ModerationAdmission _admit(Uint8List bytes,
      {int? firstAcceptanceDay, bool own = false}) {
    _sweep();
    final hashHex = bytesToHex(objectHash(bytes));
    if (_held.containsKey(hashHex)) return const ModerationAdmission.kept();
    if (_rejected.containsKey(hashHex)) {
      return const ModerationAdmission.rejected('rejected before');
    }
    // In transit: carried on; built here after all, it is held below and
    // leaves the transit (E-20 N-5 a over E-24).
    if (_transit.contains(hashHex) && !own) {
      return const ModerationAdmission.inTransit();
    }
    final prior = _notHeld[hashHex];
    // An object waiting for something (its check said "not held") is
    // checked again whenever its bytes are here — what it waited for may
    // have arrived.
    if (prior != null &&
        prior.awaiting == null &&
        !own &&
        _stillNotHeld(hashHex, prior)) {
      return const ModerationAdmission.notHeld('not held before');
    }
    if (bytes.length > kDurableObjectAtMost) {
      return _reject(hashHex, 'larger than the transport carries');
    }
    final o = ModerationObject.parse(bytes);
    if (o == null) return _reject(hashHex, 'malformed');
    final check = _checks[o.kind];
    if (check == null) {
      return ModerationAdmission.notHeld(
          'no check for ${ModerationKind.name(o.kind)} yet');
    }
    final notHere = _notByIdentifier(o.kind, o.id(), own: own);
    if (notHere != null) {
      final passing = _intoTransit(o, hashHex, check);
      if (passing != null) return passing;
      _notHeldAdd(hashHex, o.kindSize, null);
      return ModerationAdmission.notHeld(notHere);
    }
    final r = check(o.body, null);
    if (r.notHeld) {
      // §16.0 "Not held" (S444 gap 30a F-5): not decidable on this device
      // yet. A phone that would not hold the language anyway keeps it as
      // of another language; otherwise it waits for what is missing.
      final ofLanguage = !phone ||
          own ||
          r.languages.isEmpty ||
          _ofHeldLanguage(r.languages);
      _notHeldAdd(hashHex, o.kindSize, r.languages.isEmpty ? null : r.languages,
          awaiting: ofLanguage ? bytesToHex(r.awaiting ?? Uint8List(0)) : null);
      _log.debug('moderation: ${hashHex.substring(0, 8)} not held: '
          '${r.incomplete}');
      return ModerationAdmission.notHeld(
          ofLanguage ? r.incomplete! : 'of another language');
    }
    if (!r.valid) return _reject(hashHex, r.refusal!);
    if (phone &&
        !own &&
        o.kind == ModerationKind.caseFile &&
        !_forVerdict.contains(hashHex)) {
      final refusal = pulledCheck(o);
      if (refusal != null) {
        _notHeldAdd(hashHex, o.kindSize, null);
        _log.debug('moderation: ${hashHex.substring(0, 8)} not held: $refusal');
        return ModerationAdmission.notHeld(refusal);
      }
    }
    if (ModerationKind.languageBound(o.kind)) {
      if (r.languages.isEmpty) return _reject(hashHex, 'no language');
      // E-20 N-6 a: an own object is held in any language; so is the
      // registration another own device deposited (§16.0 "Holders").
      if (phone &&
          !own &&
          !_ofHeldLanguage(r.languages) &&
          _ownRegistration(o) == null) {
        _notHeldAdd(hashHex, o.kindSize, r.languages);
        return const ModerationAdmission.notHeld('of another language');
      }
    }
    if (bytes.length > limitOf(o.budget)) {
      return _reject(hashHex, 'larger than its part of the budget');
    }
    // §16.5: "a holder keeps per pseudonym only the highest generation";
    // §16.3: it "replaces a held entry of a `channelId` only by one with a
    // higher counter". A version that is not higher than the held one is
    // refused into the rejected set, so that it is never fetched or named
    // again (§16.0 "Rejected identifiers"); the held one it replaces goes
    // there too once the newcomer is kept.
    final fate = _fateOf(o, _retention);
    _Held? replaced;
    RegistrationSibling? sibling;
    final slot = fate.slot;
    if (slot != null) {
      final current = _held[_slots[slot] ?? ''];
      if (current != null) {
        if (_fate(current).rank >= fate.rank) {
          final came = !own && _fate(current).rank == fate.rank
              ? _ownRegistration(o)
              : null;
          if (came == null) {
            return _reject(hashHex,
                'not newer than the held ${ModerationKind.name(o.kind)}');
          }
          // §16.5: two own devices deposited different objects of one
          // generation. The own first generation without an age gives way,
          // and an own registration anew gives way to a renewal; the one
          // held notes what the other named, for the next generation.
          final was = Registration.parse(current.object.body)!;
          final gives = current.marks.built &&
              was.isFirst &&
              (attestedMinute(current.marks.attestations) == null ||
                  !came.isFirst);
          final beside = _besides(current.sibling, gives ? was : came);
          if (!gives) {
            current.sibling = beside;
            _persistHeld(current);
            return _reject(hashHex, 'beside the held own registration');
          }
          sibling = beside;
          _evict(current, 'gave way to another own registration');
        } else {
          // §16.3: "the language never changes (§24.3), and a holder refuses
          // a renewal that names another language".
          if (o.kind == ModerationKind.directoryEntry) {
            final was = DirectoryEntry.parse(current.object.body)?.language;
            if (was != null && !r.languages.contains(was)) {
              return _reject(
                  hashHex, 'another language than the held directory entry');
            }
          }
          replaced = current;
        }
      }
    }
    final today = _today;
    var day = firstAcceptanceDay == null || firstAcceptanceDay > today
        ? today
        : firstAcceptanceDay;
    // Built here after being carried in transit: its attestations stay, and
    // with them the age it had in transit ([_transitDay]).
    final carriedMarks = _transitMarks[hashHex];
    final since = carriedMarks == null
        ? null
        : attestedMinute(carriedMarks.attestations);
    if (since != null && since ~/ Duration.minutesPerDay < day) {
      day = since ~/ Duration.minutesPerDay;
    }
    final h = _Held(o, hashHex, _nowMinutes, day, carriedMarks)
      ..fate = fate
      ..sibling = sibling;
    // Out of the transit before it counts as held: one object, counted once
    // in its part.
    _transitDrop(hashHex);
    _index(h);
    _persistHeld(h);
    _fit(o.budget);
    if (!_held.containsKey(hashHex)) {
      return const ModerationAdmission.rejected('limit exceeded');
    }
    if (replaced != null && _held.containsKey(replaced.hashHex)) {
      // §16.5, §16.3: the newcomer keeps the age the replaced one carried.
      _inherit(h, replaced);
      _evict(replaced, 'superseded');
      _slots[slot!] = hashHex;
    }
    _notHeldRemove(hashHex);
    _transitMarks.remove(hashHex);
    // An arrival is an event for the retention (§16.4 "Procedure
    // duration"): an object of a procedure let go here is let go at once.
    _retire();
    if (!_held.containsKey(hashHex)) {
      return const ModerationAdmission.rejected('retention over');
    }
    return const ModerationAdmission.kept();
  }

  /// [o] as a registration of a pseudonym of this device's identities, or
  /// `null`. Only an own device can sign one (§16.5 "Key validity").
  Registration? _ownRegistration(ModerationObject o) {
    if (o.kind != ModerationKind.registration) return null;
    final r = Registration.parse(o.body);
    return r != null && ownPseudonym?.call(r.pseudonym) == true ? r : null;
  }

  /// [prior] and the registration [r] beside the held one, together.
  static RegistrationSibling _besides(
          RegistrationSibling? prior, Registration r) =>
      (
        languages: {...?prior?.languages, ...r.languages}.toList()..sort(),
        over18: (prior?.over18 ?? true) && r.over18,
        juryOptIn: (prior?.juryOptIn ?? true) && r.juryOptIn,
      );

  /// What own devices deposited beside the held registration of [pseudonym]
  /// in the same generation (§16.5), or `null`.
  RegistrationSibling? registrationSiblingOf(Uint8List pseudonym) =>
      _held[_slots['r:${bytesToHex(pseudonym)}'] ?? '']?.sibling;

  // ── A case fetched to check a verdict (§16.0 "Not held") ──────────────

  /// Hashes (hex of the 16 B identifier hash) of the cases this phone
  /// fetches only to check a verdict of its languages (D-148 "one fetch per
  /// verdict", §16.4 "A verdict on a phone"). Memory: after a start the
  /// verdict asks again.
  final Set<String> _forVerdict = {};

  static String _hex16(Uint8List hash) => bytesToHex(hash.length > kIdentifierHashBytes
      ? Uint8List.sublistView(hash, 0, kIdentifierHashBytes)
      : hash);

  /// A verdict names the case [caseHash] (SHA-256 of the framed case, or
  /// its 16 B identifier hash): this device fetches it although the holding
  /// rule leaves it to others — from now on its identifier is unknown again
  /// ([knows]) and wanted ([wouldKeep]), and the case is kept once its check
  /// passed, without the juror pull's check. On a desktop nothing changes
  /// (it holds every case).
  void fetchForVerdict(Uint8List caseHash) {
    if (phone) _forVerdict.add(_hex16(caseHash));
  }

  /// The verdict naming [caseHash] is checked: "a case fetched only to
  /// check a verdict returns to [not held] once checked" (§16.0 "Not held").
  /// A case this phone holds for its own sake (drawn for it) stays. Whether
  /// it went back.
  bool verdictChecked(Uint8List caseHash) {
    final h = _hex16(caseHash);
    _forVerdict.remove(h);
    final held = _held[h];
    if (!phone || held == null || held.object.kind != ModerationKind.caseFile) {
      return false;
    }
    if (pulled(held.object.id())) return false;
    _drop(held);
    _notHeldAdd(h, held.object.kindSize, null);
    return true;
  }

  /// A held object a later check refuses for good — a verdict, a closure
  /// with proof or a plausibility verdict that its case refuses, on a phone
  /// (the case fetched for it) and on a desktop (the case arrived after it;
  /// §16.4 "A verdict on a phone": "A verdict the check refuses is
  /// rejected"), or a case of the stock that does not hold: out of the
  /// holdings and into the rejected set, never fetched or named again (§16.0
  /// "Rejected identifiers"). [hash]: the SHA-256 of the frame or its 16 B
  /// identifier hash. Whether it was held.
  bool rejectHeld(Uint8List hash, String reason) {
    final held = _held[_hex16(hash)];
    if (held == null) return false;
    _evict(held, reason);
    return true;
  }

  // ── Checked against its case (§16.4 "A verdict on a phone") ───────────

  /// Whether the held object [hash] was checked whole against its case here.
  bool isChecked(Uint8List hash) => _held[_hex16(hash)]?.checked ?? false;

  /// What the checked verdict [hash] keeps of its case, or `null`.
  CheckedFacts? factsOf(Uint8List hash) => _held[_hex16(hash)]?.facts;

  /// The held object [hash] was checked whole against its case: remembered
  /// with it, because the case leaves and the verdict stays (§16.4
  /// "Procedure duration"). [facts]: what a jury verdict keeps of the case.
  void markChecked(Uint8List hash, {CheckedFacts? facts}) {
    final h = _held[_hex16(hash)];
    if (h == null) return;
    h.checked = true;
    h.facts ??= facts;
    _persistHeld(h);
  }

  /// The state of the rules under which the check of the stock passed the held
  /// case [hash]; 0 when none did — also for a row an earlier version wrote.
  int caseRulesOf(Uint8List hash) => _held[_hex16(hash)]?.caseRules ?? 0;

  /// The check of the stock passed the held case [hash] under [rules]:
  /// remembered with it, so that the next start does not check it again.
  void markCaseRules(Uint8List hash, int rules) {
    final h = _held[_hex16(hash)];
    if (h == null || h.caseRules == rules) return;
    h.caseRules = rules;
    _persistHeld(h);
  }

  /// Whether the held temp-hide object or quorum proof [hash] was valid here
  /// once.
  bool quorumSeen(Uint8List hash) => _held[_hex16(hash)]?.quorumSeen ?? false;

  /// The held temp-hide object or quorum proof [hash] is valid here: every
  /// named report held, aged and in order, every reporter qualified (§16.6
  /// "Until a checker holds every report the proof names …"). Remembered with
  /// it: a later generation of a reporter's registration does not take that
  /// back (§16.5 "takes effect from that generation on"). Whether it is new.
  bool markQuorumSeen(Uint8List hash) {
    final h = _held[_hex16(hash)];
    if (h == null || h.quorumSeen) return false;
    h.quorumSeen = true;
    _persistHeld(h);
    return true;
  }

  /// Whether this device built the held object [hash].
  bool builtHere(Uint8List hash) =>
      _held[_hex16(hash)]?.marks.built ?? false;

  /// The held directory entry of [channelIdHex] — the one in its slot
  /// (§16.3: replaced only by one with a higher counter).
  ModerationObject? directoryEntryOf(String channelIdHex) =>
      _held[_slots['d:$channelIdHex'] ?? '']?.object;

  /// Writes the changed [factsOf] the held object [hash].
  void saveFacts(Uint8List hash) {
    final h = _held[_hex16(hash)];
    if (h != null) _persistHeld(h);
  }

  /// The minute the age of [hash] counts from as the periods count it (live:
  /// the start of its UTC day), or `null` while it has no age.
  int? countedMinuteOf(Uint8List hash) {
    final m = _marksAt(_hex16(hash));
    final since = m == null ? null : attestedMinute(m.attestations);
    return since == null ? null : _retention.startOf(since);
  }

  /// The minute this device accepted the held object [hash], counted as
  /// [countedMinuteOf]; `null` when it is not held.
  int? acceptedMinuteOf(Uint8List hash) {
    final h = _held[_hex16(hash)];
    return h == null ? null : _retention.startOf(h.acceptedMinutes);
  }

  /// Called before an object leaves the holdings, all of one retention
  /// before the first of them goes; may be called twice for one object.
  void Function(ModerationObject leaving)? onLeaving;

  /// Set by the desk: a verdict, a closure with proof or a plausibility
  /// verdict with votes ends its procedure only once it is checked ("Until it
  /// has checked it, the verdict has no effect", §16.4). Without a desk every
  /// one ends it.
  bool endsOnlyChecked = false;

  // ── Spent reports (§16.4 "The case") ──────────────────────────────────

  /// Whether the report [reportHashHex] (SHA-256 of its frame) was carried in
  /// a closed case that has left this device.
  bool isSpent(String reportHashHex) => _spent.containsKey(reportHashHex);

  /// All of them. Those of a closed case still held here are read from it.
  Set<String> get spentReports => _spent.keys.toSet();

  /// The reports of a closed case that leaves this device: "a report carried
  /// in a closed case is spent and does not count again" (§16.4), also once
  /// nothing here names the case any more.
  void markSpent(Iterable<String> reportHashesHex) {
    for (final h in reportHashesHex) {
      if (_spent.containsKey(h)) continue;
      _spent[h] = _nowMinutes;
      _put(DeviceStore.areaModerationSpent, h, {'t': _nowMinutes});
    }
    while (_spent.length > kSpentAtMost) {
      final oldest = _spent.keys.first;
      _spent.remove(oldest);
      _forget(DeviceStore.areaModerationSpent, oldest);
    }
  }

  // ── Retention (§16.4 "Procedure duration") ────────────────────────────

  /// The minute the age of [h] counts from: the earliest of two attestations
  /// under different witness keys (§16.0), or — while it has no attested
  /// age — the minute this node accepted it; in the live network the start
  /// of that UTC day.
  int _ageOf(_Held h) => _retention.startOf(
      attestedMinute(h.marks.attestations) ?? h.acceptedMinutes);

  _Fate _fate(_Held h) => h.fate ??= _fateOf(h.object, _retention);

  /// Lets go what §16.4 "Procedure duration" lets go, at the event that asks
  /// (an arrival, an edge — [stateRoot] —, or the wiring): "a case, its case
  /// heads, its votes and its closure leave the moderation channel 30 days
  /// (beta network …) after the closure, counted from the age of the
  /// closure object … verdicts and tombstones stay"; "a temp-hide object and
  /// a consumption object 30 days after the end of their window"; "a quorum
  /// proof stays". "A node that has let such an object go does not fetch it
  /// again": it goes into the rejected set. An action verdict "takes the
  /// place of a closure object of the same case", so a held verdict ends its
  /// procedure before any closure does; a closure "without result" of form 1
  /// (and a "plausible" without votes) counts only from the case's age plus
  /// the procedural deadline (`closureEffective`). How many went.
  int retire() => _retire();

  int _retire() {
    if (_held.isEmpty) return 0;
    final now = _nowMinutes;
    final starts = <String, int>{};
    final roundToCase = <String, String>{};
    final loose = <String, String>{};
    final placements = <String, Map<String, int>>{}; // procedure → case → day
    for (final h in _held.values) {
      final f = _fate(h);
      final m = f.member;
      final p = f.procedure;
      if (p != null && m != null) (placements[p] ??= {})[m] = f.day;
      if (f.start && m != null) {
        final a = _ageOf(h);
        final s = starts[m];
        if (s == null || a < s) starts[m] = a;
      }
      for (final r in f.rounds) {
        if (m != null) roundToCase[r] = m;
      }
      final e = f.ends;
      final k = f.loose;
      if (e != null && k != null) {
        final prior = loose[k];
        loose[k] = prior == null || prior == e ? e : '';
      }
    }
    // The end of each procedure: (minute, by a verdict).
    final ends = <String, (int, bool)>{};
    for (final h in _held.values) {
      final f = _fate(h);
      final id = f.ends;
      if (id == null) continue;
      // An unchecked verdict ends nothing. A closure whose proof is unchecked
      // is worth one without a proof ([guarded]): it counts by its age, from
      // the deadline on (§16.4 "Precedence", `closureEffective`).
      final unchecked = endsOnlyChecked && !f.guarded && !h.checked;
      if (unchecked && f.verdictEnd) continue;
      final age = _ageOf(h);
      final at = f.guarded || unchecked
          ? _max(age, (starts[id] ?? age) + _retention.deadlineMinutes)
          : age;
      final prior = ends[id];
      if (prior == null ||
          (f.verdictEnd && !prior.$2) ||
          (f.verdictEnd == prior.$2 && at < prior.$1)) {
        ends[id] = (at, f.verdictEnd);
      }
    }
    // §16.4 "The case": a placement that yields leaves with the one that
    // holds (`CaseFile.holdsAgainst`: the earlier day, then the smaller hash).
    for (final days in placements.values) {
      if (days.length < 2) continue;
      final order = days.keys.toList()
        ..sort((a, b) {
          final d = days[a]!.compareTo(days[b]!);
          return d != 0 ? d : a.compareTo(b);
        });
      final end = ends[order.first];
      if (end == null) continue;
      for (final id in order.skip(1)) {
        ends.putIfAbsent(id, () => end);
      }
    }
    // One that arrives after its closed procedure has left — every report of
    // it is spent — leaves its retention after its own age.
    for (final h in _held.values) {
      final f = _fate(h), m = f.member;
      if (m == null || f.reports.isEmpty || ends.containsKey(m)) continue;
      if (f.reports.every(_spent.containsKey)) {
        ends[m] = (starts[m] ?? _ageOf(h), false);
      }
    }
    final out = <_Held>[];
    for (final h in _held.values) {
      final f = _fate(h);
      final w = f.window;
      if (w != null) {
        if (now >= _ageOf(h) + w) out.add(h);
        continue;
      }
      var id = f.member ?? roundToCase[f.roundHash];
      if (id == null && f.roundHash != null) {
        final viaLoose = loose[f.loose];
        if (viaLoose != null && viaLoose.isNotEmpty) id = viaLoose;
      }
      if (id == null) continue;
      final end = ends[id];
      if (end != null && now >= end.$1 + _retention.closedMinutes) out.add(h);
    }
    for (final h in out) {
      if (h.object.kind != ModerationKind.caseFile) continue;
      final c = CaseFile.parse(h.object.body);
      if (c != null) markSpent(c.reportHashes);
    }
    // Told of all before the first goes: what one leaves behind may need
    // another of the same procedure.
    for (final h in out) {
      onLeaving?.call(h.object);
    }
    for (final h in out) {
      _evict(h, 'retention over');
    }
    if (out.isNotEmpty) {
      _log.info('moderation: ${out.length} object(s) let go after their '
          'retention');
    }
    return out.length;
  }

  static int _max(int a, int b) => a > b ? a : b;

  /// On a phone, another's report, vote or consumption object younger than
  /// 24 h (by the age its identifier stated, else from now): checked as a
  /// held one — refused into the rejected set as a desktop refuses it, so
  /// both keep the same root — and carried in transit (E-24) within the
  /// part of the budget it draws on (§16.0 "Holders"): a part it overflows
  /// is fitted as for a held newcomer ([_fit]), and refused it goes into the
  /// rejected set ("limit exceeded"). `null`: not for the transit (older,
  /// another kind); the caller puts it into the not-held set.
  ModerationAdmission? _intoTransit(
      ModerationObject o, String hashHex, ModerationAgedCheck check) {
    if (!phone || !ModerationTransit.carries(o.kind)) return null;
    final now = _nowMinutes;
    final origin = _transit.takeNamed(hashHex) ?? now;
    if (!ModerationTransit.young(origin, now)) return null;
    final r = check(o.body, null);
    // The transit kinds (report, vote, consumption) have no check that
    // waits; one that did would not be carried.
    if (r.notHeld) return null;
    if (!r.valid) return _reject(hashHex, r.refusal!);
    if (o.bytes.length > limitOf(o.budget)) {
      return _reject(hashHex, 'larger than its part of the budget');
    }
    _transit.add(o, hashHex, origin, now);
    _countTransit(o, 1);
    _notHeldRemove(hashHex);
    _newcomer = hashHex;
    _fit(o.budget);
    if (!_transit.contains(hashHex)) {
      return const ModerationAdmission.rejected('limit exceeded');
    }
    return const ModerationAdmission.inTransit();
  }

  /// The objects of [b] the trimming looks at: the held ones and, on a
  /// phone, those in transit (§16.0 "Holders").
  Iterable<_Trim> _inPart(ModerationBudget b) sync* {
    for (final h in _held.values) {
      if (h.object.budget != b) continue;
      yield _Trim(h.hashHex, h.object.kind, h.firstAcceptanceDay,
          h.acceptedMinutes, h);
    }
    for (final e in _transit.entries) {
      if (e.object.budget != b) continue;
      yield _Trim(
          e.hashHex, e.object.kind, _transitDay(e), e.takenMinutes, null);
    }
  }

  /// Trims [b] newest-first by first-acceptance day until it fits; objects
  /// that never give way (§16.4) are no candidates — held or in transit.
  void _fit(ModerationBudget b) {
    var n = 0;
    Set<String>? named;
    while (bytesIn(b) > limitOf(b)) {
      _Trim? newest;
      _Trim? newcomerNamed;
      for (final c in _inPart(b).toList()) {
        // A case, vote or verdict-type object that was just offered is
        // itself the newest — it is the candidate, never one already here.
        if (!moderationTrimmable(c.kind) && !_isNewcomer(c.hashHex)) continue;
        // §16.4 "Eviction protection" (S444 gap 30a F-7, 30f F-38 a): a
        // report a held quorum proof or a held temp-hide object names is
        // not trimmed as long as that object is held — in transit too. A
        // newcomer such an object names gives way only when nothing else
        // can.
        if (c.kind == ModerationKind.report &&
            (named ??= _reportsNamedByHeldCsam()).contains(c.hashHex)) {
          if (_isNewcomer(c.hashHex)) newcomerNamed = c;
          continue;
        }
        if (newest == null || _newer(c, newest)) newest = c;
      }
      newest ??= newcomerNamed;
      if (newest == null) break;
      final held = newest.held;
      if (held != null) {
        _evict(held, 'limit exceeded');
      } else {
        // In transit: into the rejected set as on a desktop (_reject takes
        // it out of the transit and its bytes out of the part).
        _reject(newest.hashHex, 'limit exceeded');
      }
      n++;
    }
    if (n > 0) {
      _trimmed[b] = (_trimmed[b] ?? 0) + n;
      _log.info('moderation: $n object(s) trimmed from the ${b.name} part '
          '(${limitOf(b)} B)');
    }
  }

  /// The identifier hashes (hex of the first 16 B, as held) of the reports
  /// the held quorum proofs and temp-hide objects name (kind
  /// [ModerationKind.csam], types 1 and 3; `csam_objects.dart` names each
  /// by the SHA-256 of its frame). Read from the holdings each time, so a
  /// report is free again once no held object names it.
  Set<String> _reportsNamedByHeldCsam() => {
        for (final h in _held.values)
          if (h.object.kind == ModerationKind.csam)
            for (final r in CsamQuorumObject.parse(h.object.body)?.reportHashes ??
                const <Uint8List>[])
              if (r.length >= kIdentifierHashBytes)
                bytesToHex(Uint8List.sublistView(r, 0, kIdentifierHashBytes)),
      };

  /// The object being admitted right now (held or into the transit):
  /// accepted this minute and the last one taken.
  bool _isNewcomer(String hashHex) => hashHex == _newcomer;
  String? _newcomer;

  /// Newest first by first-acceptance day, then by acceptance time (a held
  /// object's acceptance, the minute this phone took one in transit);
  /// within the same minute the object being admitted is the newest.
  bool _newer(_Trim a, _Trim b) {
    var c = a.day.compareTo(b.day);
    if (c != 0) return c > 0;
    c = a.minute.compareTo(b.minute);
    if (c != 0) return c > 0;
    final na = _isNewcomer(a.hashHex), nb = _isNewcomer(b.hashHex);
    if (na != nb) return na;
    return a.hashHex.compareTo(b.hashHex) > 0;
  }

  void _index(_Held h) {
    _held[h.hashHex] = h;
    _newcomer = h.hashHex;
    final b = h.object.budget;
    _bytes[b] = bytesIn(b) + h.object.bytes.length;
    final slot = _fate(h).slot;
    if (slot != null) _slots.putIfAbsent(slot, () => h.hashHex);
  }

  void _evict(_Held h, String reason) {
    onLeaving?.call(h.object);
    _drop(h);
    _reject(h.hashHex, reason);
  }

  /// Takes [h] out of the holdings (memory, its part, the database).
  void _drop(_Held h) {
    _held.remove(h.hashHex);
    if (_isNewcomer(h.hashHex)) _newcomer = null;
    final slot = _fate(h).slot;
    if (slot != null && _slots[slot] == h.hashHex) _slots.remove(slot);
    final c = h.carried;
    if (c != null && _carriedBy[c.hashHex] == h.hashHex) {
      _carriedBy.remove(c.hashHex);
    }
    final b = h.object.budget;
    _bytes[b] = bytesIn(b) - h.object.bytes.length;
    _forget(DeviceStore.areaModerationObjects, h.hashHex);
  }

  ModerationAdmission _reject(String hashHex, String reason) {
    _notHeldRemove(hashHex);
    _transitDrop(hashHex);
    _transitMarks.remove(hashHex);
    _rejected[hashHex] = _nowMinutes;
    _put(DeviceStore.areaModerationRejected, hashHex, {'t': _nowMinutes});
    if (_rejected.length > kRejectedAtMost) {
      final oldest = _oldestOf(_rejected.entries, (v) => v);
      _rejected.remove(oldest);
      _forget(DeviceStore.areaModerationRejected, oldest);
    }
    _log.debug('moderation: ${hashHex.substring(0, 8)} rejected: $reason');
    return ModerationAdmission.rejected(reason);
  }

  void _notHeldAdd(String hashHex, int kindSize, Set<String>? languages,
      {String? awaiting}) {
    final langs = languages == null ? null : Set<String>.unmodifiable(languages);
    _notHeld[hashHex] = _NotHeld(_nowMinutes, kindSize, langs, awaiting);
    _persistNotHeld(hashHex, _notHeld[hashHex]!);
    if (_notHeld.length > kNotHeldAtMost) {
      final oldest = _oldestOf(_notHeld.entries, (v) => v.minutes);
      _notHeld.remove(oldest);
      _forget(DeviceStore.areaModerationNotHeld, oldest);
    }
  }

  /// `'w'`: what it waits for (hex; absent when it waits for nothing).
  void _persistNotHeld(String hashHex, _NotHeld n) =>
      _put(DeviceStore.areaModerationNotHeld, hashHex, {
        't': n.minutes,
        'k': n.kindSize,
        if (n.languages != null) 'l': (n.languages!.toList()..sort()),
        if (n.awaiting != null) 'w': n.awaiting,
      });

  /// What [key] stood for has arrived (a directory entry: the publisher
  /// registration of its owner, S444 gap 30a F-5) — or, with no [key],
  /// anything a waiting object may need. Every not-held identifier that
  /// waits for it stays in the not-held set (the root does not move) but
  /// is fetched again at the next naming or edge, as §16.0 "Not held" says
  /// ("fetched as soon as the device needs it … and then leaves the set");
  /// a phone that does not hold its language keeps it as not held. The
  /// trigger belongs to the wiring (not wired, S443 E-2). How many were
  /// released.
  int releaseAwaiting([Uint8List? key]) {
    final want = key == null ? null : bytesToHex(key);
    var n = 0;
    for (final e in _notHeld.entries.toList()) {
      final w = e.value.awaiting;
      if (w == null || (want != null && w != want)) continue;
      final released =
          _NotHeld(e.value.minutes, e.value.kindSize, e.value.languages);
      _notHeld[e.key] = released;
      _persistNotHeld(e.key, released);
      n++;
    }
    return n;
  }

  /// Whether [hash] is in the not-held set waiting for something.
  bool isAwaiting(Uint8List hash) => _notHeld[bytesToHex(hash)]?.awaiting != null;

  void _notHeldRemove(String hashHex) {
    if (_notHeld.remove(hashHex) != null) {
      _forget(DeviceStore.areaModerationNotHeld, hashHex);
    }
  }

  /// The key of the oldest entry; among equals the first inserted.
  static String _oldestOf<V>(
      Iterable<MapEntry<String, V>> entries, int Function(V) minutes) {
    MapEntry<String, V>? oldest;
    for (final e in entries) {
      if (oldest == null || minutes(e.value) < minutes(oldest.value)) oldest = e;
    }
    return oldest!.key;
  }

  // ── Persistence ─────────────────────────────────────────────────────

  /// `'w'`: the attestations it keeps (base64 each), `'c'`: known only from
  /// the cover stream (B11; both absent before); `'x'`: what it carries,
  /// as its appendix (base64; K2b, absent when it carries nothing); `'o'`:
  /// built on this device, `'n'`: the namers asked for a further fetch
  /// (K11, D-149; absent when not built / none asked); `'s'`: the one
  /// further fetch of an object fetched by naming is spent (S467 E-69,
  /// absent otherwise — older versions ignore it); `'p'`, `'l'`: a
  /// registration's [_Held.priorRenewedAtMinute] and
  /// [_Held.lapsedFromMinute] (§16.5 lapse rule; absent when `null`); `'v'`:
  /// checked whole against its case, `'vf'`: what a checked jury verdict
  /// keeps of the case ([CheckedFacts]; both absent otherwise — older
  /// versions ignore them); `'cr'`: a case's [_Held.caseRules] (absent when
  /// 0 — an older version ignores it and writes the row without it); `'q'`:
  /// [_Held.quorumSeen] (absent otherwise, ignored alike); `'fk'`: an own
  /// registration's [_Held.sibling] (absent otherwise, ignored alike).
  void _persistHeld(_Held h) => _put(DeviceStore.areaModerationObjects, h.hashHex, {
        'b': base64Encode(h.object.bytes),
        'a': h.acceptedMinutes,
        'd': h.firstAcceptanceDay,
        ..._marksRow(h.marks),
        if (h.carried != null) 'x': base64Encode(h.carried!.appendix),
        if (h.marks.built) 'o': true,
        if (h.priorRenewedAtMinute != null) 'p': h.priorRenewedAtMinute,
        if (h.lapsedFromMinute != null) 'l': h.lapsedFromMinute,
        if (h.checked) 'v': true,
        if (h.facts != null) 'vf': h.facts!.toJson(),
        if (h.caseRules != 0) 'cr': h.caseRules,
        if (h.quorumSeen) 'q': true,
        if (h.sibling case final s?)
          'fk': {'l': s.languages, 'o': s.over18, 'j': s.juryOptIn},
      });

  /// The `'fk'` of a loaded row; damaged, there is none.
  static RegistrationSibling? _siblingOf(Object? v) {
    if (v is! Map) return null;
    final l = v['l'], o = v['o'], j = v['j'];
    if (l is! List || o is! bool || j is! bool) return null;
    final languages = l.whereType<String>().toList();
    return languages.isEmpty
        ? null
        : (languages: languages, over18: o, juryOptIn: j);
  }

  /// The carried object of a loaded row (`'x'`), checked again as on a
  /// fetch; a row whose appendix no longer fits carries nothing.
  void _loadCarried(_Held h, Object? x) {
    if (x is! String) return;
    final e = attestationEnvelopeRead(base64Decode(x));
    if (e == null || e.appendix != null) return;
    final c = _carriedFor(h, e.object, e.attestations);
    if (c != null) _takeCarried(h, c);
  }

  /// The marks a held object's row and a row of the transit share
  /// ([ModerationTransit.kMarkKeys]; read by [_marksOf]). [_Marks.built]
  /// stands in the held row alone: in a row of the transit `'o'` is the
  /// origin.
  static Map<String, dynamic> _marksRow(_Marks m) => {
        if (m.attestations.isNotEmpty)
          'w': [for (final a in m.attestations) base64Encode(a.bytes)],
        if (m.coverOnly != null) 'c': m.coverOnly,
        if (m.asked.isNotEmpty) 'n': m.asked.toList(),
        if (m.spent) 's': true,
      };

  static _Marks _marksOf(Map<String, dynamic> row) {
    final w = row['w'], n = row['n'];
    return _Marks([
      if (w is List)
        for (final s in w.whereType<String>())
          ?DurableAttestation.parse(base64Decode(s)),
    ], row['c'] as bool?, {
      if (n is List) ...n.whereType<String>(),
    }, row['o'] == true, row['s'] == true);
  }

  void _put(String area, String key, Map<String, dynamic> value) {
    try {
      _db?.putEntry(area, key, value);
    } catch (e) {
      _log.warn('moderation: persist $area failed: $e');
    }
  }

  void _forget(String area, String key) {
    try {
      _db?.removeEntry(area, key);
    } catch (e) {
      _log.warn('moderation: remove from $area failed: $e');
    }
  }

  /// After loading: of two held objects in one replacement slot (a start
  /// that ended between keeping the newer and letting the older go) the
  /// higher rank stays, the other goes into the rejected set.
  void _settleSlots() {
    final best = <String, _Held>{};
    final out = <_Held>[];
    for (final h in _held.values) {
      final f = _fate(h);
      final slot = f.slot;
      if (slot == null) continue;
      final b = best[slot];
      if (b == null) {
        best[slot] = h;
      } else if (f.rank > _fate(b).rank ||
          (f.rank == _fate(b).rank && h.hashHex.compareTo(b.hashHex) < 0)) {
        out.add(b);
        best[slot] = h;
      } else {
        out.add(h);
      }
    }
    for (final h in out) {
      _evict(h, 'superseded');
    }
    for (final e in best.entries) {
      _slots[e.key] = e.value.hashHex;
    }
  }

  /// Loads the holdings from the database. The hash is recomputed from the
  /// bytes, never taken from the key: a row whose key does not match its
  /// content must not come back under a false name.
  void load() {
    final db = _db;
    if (db == null) return;
    try {
      for (final e in db.loadArea(DeviceStore.areaModerationRejected).entries) {
        _rejected[e.key] = (e.value['t'] as num?)?.toInt() ?? 0;
      }
      final spent = [
        for (final e in db.loadArea(DeviceStore.areaModerationSpent).entries)
          (hash: e.key, minute: (e.value['t'] as num?)?.toInt() ?? 0),
      ]..sort((a, b) => a.minute.compareTo(b.minute));
      for (final s in spent) {
        _spent[s.hash] = s.minute;
      }
      for (final e in db.loadArea(DeviceStore.areaModerationNotHeld).entries) {
        final k = (e.value['k'] as num?)?.toInt();
        if (k == null) continue;
        final l = e.value['l'];
        _notHeld[e.key] = _NotHeld((e.value['t'] as num?)?.toInt() ?? 0, k,
            l is List ? Set.unmodifiable(l.whereType<String>()) : null,
            e.value['w'] as String?);
      }
      for (final e in db.loadArea(DeviceStore.areaModerationObjects).entries) {
        try {
          final bytes = base64Decode(e.value['b'] as String);
          final o = ModerationObject.parse(bytes);
          if (o == null) continue;
          final hashHex = bytesToHex(objectHash(bytes));
          final accepted = (e.value['a'] as num?)?.toInt() ?? 0;
          final h = _Held(o, hashHex, accepted,
              (e.value['d'] as num?)?.toInt() ?? accepted ~/ (24 * 60),
              _marksOf(e.value))
            ..priorRenewedAtMinute = (e.value['p'] as num?)?.toInt()
            ..lapsedFromMinute = (e.value['l'] as num?)?.toInt()
            ..checked = e.value['v'] == true
            ..facts = CheckedFacts.read(e.value['vf'])
            ..caseRules = (e.value['cr'] as num?)?.toInt() ?? 0
            ..quorumSeen = e.value['q'] == true
            ..sibling = _siblingOf(e.value['fk']);
          _index(h);
          _loadCarried(h, e.value['x']);
        } catch (_) {/* skip a damaged row */}
      }
      _newcomer = null;
      _settleSlots();
    } catch (e) {
      _log.warn('moderation: load failed: $e');
    }
    // A phone's transit (E-24); an entry that is held meanwhile goes, the
    // rest counts in its part (§16.0 "Holders").
    _transit.load();
    for (final h in [..._transit.keys]) {
      if (_held.containsKey(h)) _transit.remove(h);
    }
    for (final e in _transit.entries) {
      _countTransit(e.object, 1);
      if (e.marks.isEmpty) continue;
      try {
        _transitMarks[e.hashHex] = _marksOf(e.marks)..minute = e.takenMinutes;
      } catch (_) {/* damaged marks: carried without them */}
    }
  }
}

/// An object of a part as the trimming sees it ([ModerationStore._fit]):
/// held ([held] set) or in transit.
class _Trim {
  final String hashHex;
  final int kind;

  /// First-acceptance day (days since 1970, UTC).
  final int day;

  /// Acceptance minute: a held object's, or when this phone took it.
  final int minute;
  final _Held? held;

  const _Trim(this.hashHex, this.kind, this.day, this.minute, this.held);
}
