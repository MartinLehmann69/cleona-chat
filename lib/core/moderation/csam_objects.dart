/// The objects of the CSAM special procedure (v4_2 §16.6; moderation block
/// B9, S444). This file is the FORMAT and the holder's check; what the
/// objects mean together — stages, windows, the stay, the tombstone — is in
/// `csam_procedure.dart`.
///
/// ── ONE KIND, FIVE TYPES ──────────────────────────────────────────────────
///
/// §16.6 names three objects of the moderation channel — "the temp-hide
/// object …; the appeal of an admin; and the quorum proof" — and the
/// content-blind plausibility jury needs its case and its verdict (owner
/// S444 E-14 "F33 a": the verdict of the plausibility jury is an object of
/// its own, checkable like the verdict of §16.4). All five belong to the
/// channel's language, are deposited like a verdict (§16.5 "Feed-in": "An
/// objection, an appeal, a temp-hide object and a quorum proof (§16.6) are
/// deposited like a verdict") and never give way to a flood. So they share
/// ONE kind of the moderation channel ([ModerationKind.csam]) with a type
/// byte, as the channel report and the individual-post report share one
/// (`channel_report.dart`). The kind nibble keeps four numbers free.
///
/// ```
/// body = version (1) = 1 | type (1) | …
///
/// type 1 TEMP-HIDE, type 3 QUORUM PROOF (`CsamReporterQuorumProof`)
///   channelId (32) | language (2)
///   reports: count (1, = the quorum) | count × SHA-256 (32) of the report
///            object (the moderation frame, as held and hashed)
///   the `quorum` OLDEST counted CSAM reports, ordered by the minute their
///   age counts from, then by SHA-256 of the report object — the canonical
///   set of the case (§16.4 "Canonical report set"), so two holders with
///   the same attestations build the same object. The object NAMES the
///   reports, it does not carry them (owner S444 E-14 "F34 a": 200 carried
///   reports with signatures and attestations exceed one durable object of
///   64 KB; by hash 32 B each, at most 6,437 B). A checker reads the named
///   reports and their attestations from its holdings ([CsamReading]); one
///   it does not hold is "report missing" ([CsamProofStatus.reportMissing]),
///   the checker fetches it, and the object counts only once it is whole.
///
/// type 2 APPEAL (signed)
///   channelId (32) | language (2) | stage (1: 2 or 3)
///   reportSet (32)       SHA-256 over the sorted SHA-256 of the reports
///                        the appealed object carries — the same for every
///                        placement of it, whatever attestations it carries
///   signer (32)          the channel key, the owner's or an admin's
///                        publisher pseudonym the directory entry names
///   signature (64)       Ed25519 over label ‖ everything before it
///
/// type 4 PLAUSIBILITY CASE (unsigned, a function of its inputs)
///   appeal (32)          SHA-256 of the framed appeal
///   channelId (32) | language (2) | day (4, BE) | jurySize (1)
///   channelEntry: len (4) | bytes     the directory entry as held (name,
///                                     description — what the jury sees)
///   descriptions: count (1) | per text: len (2) | UTF-8
///                        the reporters' text descriptions, sorted
///                        bytewise, unique, none empty — and NOT the
///                        reports: the jury never sees evidence-post
///                        references (§16.6 "Content blindness")
///   root (32) | candidateCount (4)    as the case (`case_file.dart`)
///   excluded: count (2) | 32 each     no-repeat, sorted
///   rounds: count (2, ≥ 1) | per round: as the case
///
/// type 5 PLAUSIBILITY VERDICT (unsigned; the votes are the proof)
///   caseId (32)          SHA-256 of the framed plausibility case in round 0
///                        — what its votes name (`JuryCaseRef.caseId`)
///   caseHash (32)        with votes: SHA-256 of the framed case as it
///                        stood after the highest round a carried vote was
///                        cast in; "plausible" without votes: = caseId
///   appeal (32)          SHA-256 of the framed appeal (the `reportId` the
///                        votes sign)
///   channelId (32) | language (2) | day (4, BE) | jurySize (1)
///                        copies of the case
///   result (1)           1 = "fabricated", 2 = "plausible"
///   count (1)            "fabricated": = quorum(jurySize); "plausible":
///                        0 (after the deadline) or jurySize − quorum + 1
///                        (the quorum can no longer be reached)
///   votes: count × ( len (2, BE) | vote body (jury_vote.dart) )
///                        "fabricated": approvals only, "plausible": NO
///                        votes only; strictly ascending by key image —
///                        the canonical form of the verdict (§16.4
///                        "Canonical form"), so two assemblers holding the
///                        same votes build the same bytes
/// ```
///
/// "Plausible" without votes proves itself by nothing but the end of the
/// procedure (the quorum was not reached): like the closure "without
/// result" of §16.4 it counts only if its age lies at or after the case's
/// age + the procedural deadline. "Plausible" with votes is the closure of
/// form 2 (`verdict.dart`, collection S444 30a "F-2 b"): once the quorum
/// can no longer be reached it counts at once, carrying exactly
/// `jurySize − quorum + 1` NO votes of distinct key images (the smallest,
/// ascending; of one key image the NO with the smaller vote hash) that
/// verify against the rings of their rounds (collection S444 30f "F-39 a").
/// "Fabricated" takes the place of either, never the reverse.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/case_file.dart'
    show CarriedReport, CaseDraw, CaseRound;
import 'package:cleona/core/moderation/channel_report.dart';
import 'package:cleona/core/moderation/channel_report_ledger.dart'
    show ReporterStanding;
import 'package:cleona/core/moderation/jury_vote.dart'
    show JuryCaseRef, JuryVote, VoteCheck, VoteChoice;
import 'package:cleona/core/moderation/merkle.dart' show compareBytes;
import 'package:cleona/core/moderation/moderation_config.dart'
    hide JuryVote;
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/moderation/seat_ledger.dart'
    show CaseOutcome, SeatState;
import 'package:cleona/core/util/hex.dart' show bytesToHex;

/// The types of kind [ModerationKind.csam].
enum CsamObjectType {
  tempHide(1),
  appeal(2),
  quorumProof(3),
  plausibilityCase(4),
  plausibilityVerdict(5);

  final int code;
  const CsamObjectType(this.code);

  static CsamObjectType? of(int code) => switch (code) {
        1 => tempHide,
        2 => appeal,
        3 => quorumProof,
        4 => plausibilityCase,
        5 => plausibilityVerdict,
        _ => null,
      };
}

const int kCsamObjectVersion = 1;

/// The `consequence` the votes of a plausibility jury sign in the verdict
/// core hash (§16.4 "Verdict cryptography"): "lift the hiding" — outside
/// the indices of `JuryConsequence`, so a vote of a plausibility jury can
/// never be read as one of a §16.4 jury.
const int kPlausibilityConsequence = 0x10;

/// The reporter quorums of §16.6 "Basis of assessment" and the bands a
/// checker that cannot recount the registry checks a carried count
/// against (as `jurySize`, §16.4 "only plausibility is checked locally").
abstract final class CsamQuorums {
  /// Stage 2 — Temp-Hide: `min(100, max(10, registrations × 0.01))`.
  static const int tempHideFloor = 10;
  static const int tempHideCeiling = 100;
  static const double tempHideRate = 0.01;

  /// Stage 3 — permanent: `min(200, max(20, registrations × 0.02))`.
  static const int permanentFloor = 20;
  static const int permanentCeiling = 200;
  static const double permanentRate = 0.02;

  /// Rounded UP, as the case threshold (`CaseRules.threshold`): a tally
  /// "reaches" 10.4 only at 11.
  static int _quorum(int registrations, int floor, int ceiling, double rate) {
    if (registrations < 0) throw ArgumentError.value(registrations);
    var q = (registrations * rate - 1e-9).ceil();
    if (q < floor) q = floor;
    if (q > ceiling) q = ceiling;
    return q;
  }

  static int tempHide(int registrations) => _quorum(
      registrations, tempHideFloor, tempHideCeiling, tempHideRate);

  static int permanent(int registrations) => _quorum(
      registrations, permanentFloor, permanentCeiling, permanentRate);

  static bool plausible(CsamObjectType type, int count) => switch (type) {
        CsamObjectType.tempHide =>
          count >= tempHideFloor && count <= tempHideCeiling,
        CsamObjectType.quorumProof =>
          count >= permanentFloor && count <= permanentCeiling,
        _ => false,
      };
}

/// The temp-hide object or the quorum proof: the stage-2 or stage-3
/// reports, named by their SHA-256 (owner S444 E-14 "F34 a").
class CsamQuorumObject {
  final Uint8List bytes;
  final CsamObjectType type;
  final Uint8List channelId;
  final String language;

  /// SHA-256 of each named report object, in the canonical order (age,
  /// then hash).
  final List<Uint8List> reportHashes;

  CsamQuorumObject._(this.bytes, this.type, this.channelId, this.language,
      this.reportHashes);

  /// Stage 2 or 3.
  int get stage => type == CsamObjectType.tempHide ? 2 : 3;

  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.csam, bytes);

  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  /// What an appeal names: the same for every placement of the same
  /// reports.
  late final Uint8List reportSet = csamReportSetOf(reportHashes);

  /// The body naming [reports] (the canonical set, in its order).
  static Uint8List encode({
    required CsamObjectType type,
    required Uint8List channelId,
    required String language,
    required List<CarriedReport> reports,
  }) =>
      encodeHashes(
          type: type,
          channelId: channelId,
          language: language,
          reportHashes: [for (final r in reports) r.hash]);

  static Uint8List encodeHashes({
    required CsamObjectType type,
    required Uint8List channelId,
    required String language,
    required List<Uint8List> reportHashes,
  }) {
    if (type != CsamObjectType.tempHide && type != CsamObjectType.quorumProof) {
      throw ArgumentError('not a quorum object: $type');
    }
    final w = _Writer()
      ..u8(kCsamObjectVersion)
      ..u8(type.code)
      ..fixed(channelId, 32)
      ..language(language)
      ..u8(reportHashes.length);
    for (final h in reportHashes) {
      w.fixed(h, 32);
    }
    return w.done();
  }

  static CsamQuorumObject? parse(Uint8List body) => _guard(() {
        final r = _Reader(body);
        if (r.u8() != kCsamObjectVersion) return null;
        final type = CsamObjectType.of(r.u8());
        if (type != CsamObjectType.tempHide &&
            type != CsamObjectType.quorumProof) {
          return null;
        }
        final channelId = r.bytes(32);
        final language = r.language();
        final hashes = [for (var i = r.u8(); i > 0; i--) r.bytes(32)];
        if (!r.done) return null;
        return CsamQuorumObject._(Uint8List.fromList(body), type!, channelId,
            language, List.unmodifiable(hashes));
      });
}

/// The temp-hide object a quorum proof implies: the stage-2 quorum of the
/// same registry count is ⌈stage-3 quorum / 2⌉ (both rates, floors and
/// ceilings are in the ratio 1 : 2, rounded up), and its reports are the
/// first that many the proof names — the canonical oldest of the same
/// counted set. Its SHA-256 (of the framed object) is what a holder that
/// holds the proof but no temp-hide object names as missing (§16.0 "Not
/// held"; S444 normative gap 30a, F-8). `null` for anything but a proof.
Uint8List? impliedTempHideHash(CsamQuorumObject proof) {
  if (proof.type != CsamObjectType.quorumProof) return null;
  final n = (proof.reportHashes.length + 1) ~/ 2;
  final body = CsamQuorumObject.encodeHashes(
      type: CsamObjectType.tempHide,
      channelId: proof.channelId,
      language: proof.language,
      reportHashes: proof.reportHashes.sublist(0, n));
  return SodiumFFI()
      .sha256(ModerationObject.frame(ModerationKind.csam, body).bytes);
}

/// SHA-256 over the sorted [reportHashes].
Uint8List csamReportSetOf(List<Uint8List> reportHashes) {
  final hashes = [...reportHashes]..sort(compareBytes);
  final b = BytesBuilder(copy: false);
  for (final h in hashes) {
    b.add(h);
  }
  return SodiumFFI().sha256(b.toBytes());
}

/// What a checker reads of the reports a quorum object names — the pattern
/// of `CaseReading` (`case_assembly.dart`): the object carries hashes only,
/// the reports and their attestations come from the checker's holdings.
class CsamReading {
  /// The held report object (the moderation frame) whose SHA-256 is
  /// [reportHash], with the attestations held for it; `null` if this device
  /// does not hold it.
  final CarriedReport? Function(Uint8List reportHash) report;

  /// B11: the minute the report's age counts from, from [attestations];
  /// `null` if they do not give one (`attestedReportMinute`).
  final int? Function(Uint8List report, List<Uint8List> attestations)
      ageMinute;

  /// What this device can say about the reporter of [report] at the
  /// report's age (§16.6: every node verifies "the qualification of their
  /// reporters"). Required, so that no reading leaves it out unnoticed.
  final ReporterStanding Function(ChannelReport report, int minute) standing;

  const CsamReading(
      {required this.report, required this.ageMinute, required this.standing});
}

enum CsamProofStatus {
  /// Every named report held, valid, aged, in the canonical order.
  valid,

  /// A named report — or the attestations that give its age — is not held
  /// here; [CsamProofCheck.missing] names it, the checker fetches it
  /// (F-34 a). Not a refusal: the object may be valid.
  reportMissing,

  /// Every named report held, aged and in order, but not every reporter is
  /// qualified by the registrations held here
  /// ([CsamProofCheck.unregistered], [CsamProofCheck.unqualified]). Not a
  /// refusal: a registration or an earlier attestation may still arrive.
  reportersUnproven,

  /// The object does not hold, whatever is fetched.
  refused,
}

class CsamProofCheck {
  final CsamProofStatus status;
  final String? refusal;

  /// The SHA-256 of the named reports this device does not hold, or holds
  /// without an age (fetch them with their attestations).
  final List<Uint8List> missing;

  /// [CsamProofStatus.valid]: the named reports as held, in the object's
  /// order.
  final List<CarriedReport> reports;

  /// [CsamProofStatus.reportersUnproven]: the pseudonyms whose registration
  /// this device does not hold with an age, and those it holds as not
  /// qualified at the report's age.
  final List<Uint8List> unregistered, unqualified;

  const CsamProofCheck._(this.status, this.refusal, this.missing, this.reports,
      {this.unregistered = const [], this.unqualified = const []});

  const CsamProofCheck._refused(String why)
      : this._(CsamProofStatus.refused, why, const [], const []);

  bool get valid => status == CsamProofStatus.valid;
}

/// The structural part of the check, which needs no report: the count in
/// the band of the stage, no report named twice. `null`: holds.
String? _quorumObjectShape(CsamQuorumObject o) {
  if (!CsamQuorums.plausible(o.type, o.reportHashes.length)) {
    return 'report count ${o.reportHashes.length} outside the band of stage '
        '${o.stage}';
  }
  if ({for (final h in o.reportHashes) bytesToHex(h)}.length !=
      o.reportHashes.length) {
    return 'one report twice';
  }
  return null;
}

/// Checks a temp-hide object or quorum proof against the reports it names
/// (§16.6 "every node can thereby verify that the stage-3 quorum was
/// reached by distinct, qualified reporters"): every named report held, a
/// valid signed CSAM channel report of this channel, one per pseudonym,
/// with an age, and the order by age then hash.
///
/// A report that is held and does not hold refuses the object — its hash
/// binds its content. A report that is not held, or held without an age,
/// is [CsamProofStatus.reportMissing] (F-34 a: the checker fetches it).
/// The order is checked only once every report is read, and only after it
/// whether every reporter is qualified
/// ([CsamProofStatus.reportersUnproven]).
CsamProofCheck checkCsamQuorumObject(CsamQuorumObject o,
        {required CsamReading reading}) =>
    _checkQuorumObject(o, reading.report,
        full: (ageMinute: reading.ageMinute, standing: reading.standing));

/// [full] `null`: the holder's admission — the held reports only, no age,
/// no order, no registration (see [csamCheck]).
CsamProofCheck _checkQuorumObject(
    CsamQuorumObject o,
    CarriedReport? Function(Uint8List reportHash) report,
    {({
      int? Function(Uint8List report, List<Uint8List> attestations) ageMinute,
      ReporterStanding Function(ChannelReport report, int minute) standing,
    })? full}) {
  final shape = _quorumObjectShape(o);
  if (shape != null) return CsamProofCheck._refused(shape);
  final ch = bytesToHex(o.channelId);
  final pseudonyms = <String>{};
  final missing = <Uint8List>[];
  final held = <CarriedReport>[];
  final minutes = <int>[];
  final unregistered = <Uint8List>[], unqualified = <Uint8List>[];
  for (final h in o.reportHashes) {
    final c = report(h);
    if (c == null || bytesToHex(c.hash) != bytesToHex(h)) {
      missing.add(h);
      continue;
    }
    final r = ChannelReport.read(c.object);
    if (r == null || !r.verify()) {
      return const CsamProofCheck._refused('report not valid');
    }
    if (r.category != ReportCategory.illegalCSAM) {
      return const CsamProofCheck._refused('not a CSAM report');
    }
    if (r.type != ReportType.channel) {
      return const CsamProofCheck._refused('not a channel report');
    }
    if (bytesToHex(r.channelId) != ch) {
      return const CsamProofCheck._refused('report of another channel');
    }
    if (!pseudonyms.add(bytesToHex(r.pseudonym))) {
      return const CsamProofCheck._refused('one pseudonym twice');
    }
    if (full == null) continue;
    final m = full.ageMinute(c.object, c.attestations);
    if (m == null) {
      missing.add(h);
      continue;
    }
    held.add(c);
    minutes.add(m);
    switch (full.standing(r, m)) {
      case ReporterStanding.qualified:
        break;
      case ReporterStanding.unknown:
        unregistered.add(r.pseudonym);
      case ReporterStanding.notQualified:
        unqualified.add(r.pseudonym);
    }
  }
  if (full == null) {
    return CsamProofCheck._(
        CsamProofStatus.valid, null, List.unmodifiable(missing), const []);
  }
  if (missing.isNotEmpty) {
    return CsamProofCheck._(CsamProofStatus.reportMissing, null,
        List.unmodifiable(missing), const []);
  }
  for (var i = 1; i < held.length; i++) {
    if (minutes[i] < minutes[i - 1] ||
        (minutes[i] == minutes[i - 1] &&
            compareBytes(held[i - 1].hash, held[i].hash) >= 0)) {
      return const CsamProofCheck._refused(
          'reports not in the order of their age');
    }
  }
  if (unregistered.isNotEmpty || unqualified.isNotEmpty) {
    return CsamProofCheck._(
        CsamProofStatus.reportersUnproven, null, const [], const [],
        unregistered: List.unmodifiable(unregistered),
        unqualified: List.unmodifiable(unqualified));
  }
  return CsamProofCheck._(
      CsamProofStatus.valid, null, const [], List.unmodifiable(held));
}

/// The appeal of the channel operator (§16.6 "Admin appeal").
class CsamAppeal {
  static const String kSignLabel = 'cleona-csam-appeal-v1';
  static const int _kSigned = 1 + 1 + 32 + 2 + 1 + 32 + 32;

  final Uint8List bytes;
  final Uint8List channelId;
  final String language;
  final int stage;
  final Uint8List reportSet;
  final Uint8List signer;
  final Uint8List signature;

  CsamAppeal._(this.bytes, this.channelId, this.language, this.stage,
      this.reportSet, this.signer, this.signature);

  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.csam, bytes);

  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  /// The appeal against [target], signed by [signerPk] with [sign] (the
  /// channel key's or a publisher pseudonym's Ed25519 signature).
  factory CsamAppeal.against(
    CsamQuorumObject target, {
    required Uint8List signerPk,
    required Uint8List Function(Uint8List message) sign,
  }) {
    final signed = (_Writer()
          ..u8(kCsamObjectVersion)
          ..u8(CsamObjectType.appeal.code)
          ..fixed(target.channelId, 32)
          ..language(target.language)
          ..u8(target.stage)
          ..fixed(target.reportSet, 32)
          ..fixed(signerPk, 32))
        .done();
    final all = Uint8List.fromList([...signed, ...sign(_message(signed))]);
    return parse(all)!;
  }

  static CsamAppeal? parse(Uint8List body) => _guard(() {
        if (body.length != _kSigned + 64) return null;
        final r = _Reader(body);
        if (r.u8() != kCsamObjectVersion) return null;
        if (CsamObjectType.of(r.u8()) != CsamObjectType.appeal) return null;
        final channelId = r.bytes(32);
        final language = r.language();
        final stage = r.u8();
        if (stage != 2 && stage != 3) return null;
        final reportSet = r.bytes(32);
        final signer = r.bytes(32);
        final signature = r.bytes(64);
        return CsamAppeal._(Uint8List.fromList(body), channelId, language,
            stage, reportSet, signer, signature);
      });

  /// Point check and signature (§16.5 "Key validity" for every Ed25519 key
  /// of the class).
  bool verify() {
    final sodium = SodiumFFI();
    if (!sodium.ed25519IsValidPoint(signer)) return false;
    return sodium.verifyEd25519(
        _message(Uint8List.sublistView(bytes, 0, _kSigned)), signature, signer);
  }

  static Uint8List _message(Uint8List signed) =>
      Uint8List.fromList([...utf8.encode(kSignLabel), ...signed]);
}

/// The case of the content-blind plausibility jury (§16.6).
class PlausibilityCase {
  final Uint8List bytes;
  final Uint8List appeal;
  final Uint8List channelId;
  final String language;
  final int day;
  final int jurySize;
  final Uint8List channelEntry;
  final List<String> descriptions;
  final Uint8List root;
  final int candidateCount;
  final List<Uint8List> excluded;
  final List<CaseRound> rounds;

  PlausibilityCase._(
      this.bytes,
      this.appeal,
      this.channelId,
      this.language,
      this.day,
      this.jurySize,
      this.channelEntry,
      this.descriptions,
      this.root,
      this.candidateCount,
      this.excluded,
      this.rounds);

  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.csam, bytes);

  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  /// The hash of the case as it stood in round 0 — the key-image context of
  /// its votes over every round (B8 `CaseNaming.standard`, owner S444 E-12
  /// F-22 a).
  late final Uint8List roundZeroHash = rounds.length == 1
      ? hash
      : SodiumFFI().sha256(ModerationObject.frame(
              ModerationKind.csam, withRounds(rounds.sublist(0, 1)).bytes)
          .bytes);

  int get juryRound => rounds.last.juryRound;

  /// SHA-256 of the framed case as it stood after round [round] (what a
  /// verdict names as `caseHash`, as B8 `CaseFile.hashOfRound`).
  Uint8List hashOfRound(int round) {
    if (round < 0 || round >= rounds.length) throw RangeError.value(round);
    if (round == rounds.length - 1) return hash;
    return SodiumFFI().sha256(ModerationObject.frame(ModerationKind.csam,
            withRounds(rounds.sublist(0, round + 1)).bytes)
        .bytes);
  }

  List<Uint8List> ringOf(int round) =>
      [for (final d in rounds[round].drawn) d.registration.pseudonym];

  List<Uint8List> get drawnRecordIds =>
      [for (final r in rounds) for (final d in r.drawn) d.recordId];

  PlausibilityCase withRounds(List<CaseRound> newRounds) => parse(encode(
        appeal: appeal,
        channelId: channelId,
        language: language,
        day: day,
        jurySize: jurySize,
        channelEntry: channelEntry,
        descriptions: descriptions,
        root: root,
        candidateCount: candidateCount,
        excluded: excluded,
        rounds: newRounds,
      ))!;

  static Uint8List encode({
    required Uint8List appeal,
    required Uint8List channelId,
    required String language,
    required int day,
    required int jurySize,
    required Uint8List channelEntry,
    required List<String> descriptions,
    required Uint8List root,
    required int candidateCount,
    required List<Uint8List> excluded,
    required List<CaseRound> rounds,
  }) {
    final w = _Writer()
      ..u8(kCsamObjectVersion)
      ..u8(CsamObjectType.plausibilityCase.code)
      ..fixed(appeal, 32)
      ..fixed(channelId, 32)
      ..language(language)
      ..u32(day)
      ..u8(jurySize)
      ..u32(channelEntry.length)
      ..raw(channelEntry)
      ..u8(descriptions.length);
    for (final d in descriptions) {
      final t = Uint8List.fromList(utf8.encode(d));
      w
        ..u16(t.length)
        ..raw(t);
    }
    w
      ..fixed(root, 32)
      ..u32(candidateCount)
      ..u16(excluded.length);
    for (final e in excluded) {
      w.fixed(e, 32);
    }
    w.u16(rounds.length);
    for (final round in rounds) {
      w
        ..u16(round.juryRound)
        ..u32(round.basis.length)
        ..raw(round.basis)
        ..u8(round.drawn.length);
      for (final d in round.drawn) {
        w
          ..u16(d.registration.bytes.length)
          ..raw(d.registration.bytes)
          ..u32(d.leafIndex)
          ..u8(d.proof.length);
        for (final p in d.proof) {
          w.fixed(p, 32);
        }
      }
    }
    return w.done();
  }

  static PlausibilityCase? parse(Uint8List body) => _guard(() {
        final r = _Reader(body);
        if (r.u8() != kCsamObjectVersion) return null;
        if (CsamObjectType.of(r.u8()) != CsamObjectType.plausibilityCase) {
          return null;
        }
        final appeal = r.bytes(32);
        final channelId = r.bytes(32);
        final language = r.language();
        final day = r.u32();
        final jurySize = r.u8();
        final channelEntry = r.bytes(r.u32());
        final texts = <Uint8List>[];
        for (var i = r.u8(); i > 0; i--) {
          final t = r.bytes(r.u16());
          if (t.isEmpty) return null;
          texts.add(t);
        }
        if (!_strictlyAscending(texts)) return null;
        final descriptions = [for (final t in texts) utf8.decode(t)];
        final root = r.bytes(32);
        final candidateCount = r.u32();
        final excluded = [for (var i = r.u16(); i > 0; i--) r.bytes(32)];
        if (!_strictlyAscending(excluded)) return null;
        final rounds = <CaseRound>[];
        final roundCount = r.u16();
        if (roundCount < 1) return null;
        for (var i = 0; i < roundCount; i++) {
          if (r.u16() != i) return null;
          final basis = r.bytes(r.u32());
          final drawn = <CaseDraw>[];
          for (var j = r.u8(); j > 0; j--) {
            final reg = Registration.parse(r.bytes(r.u16()));
            if (reg == null) return null;
            final leafIndex = r.u32();
            if (leafIndex >= candidateCount) return null;
            final proof = [for (var k = r.u8(); k > 0; k--) r.bytes(32)];
            drawn.add(CaseDraw(reg, leafIndex, proof));
          }
          rounds.add(CaseRound(i, basis, drawn));
        }
        if (!r.done) return null;
        return PlausibilityCase._(
            Uint8List.fromList(body),
            appeal,
            channelId,
            language,
            day,
            jurySize,
            channelEntry,
            List.unmodifiable(descriptions),
            root,
            candidateCount,
            List.unmodifiable(excluded),
            List.unmodifiable(rounds));
      });
}

/// The verdict of the content-blind plausibility jury as an object of its
/// own (owner S444 E-14 "F33 a"), built as the verdict of §16.4
/// (`verdict.dart`): a device that fetches the plausibility case can check
/// it whole without holding a single vote — a phone ends the hiding on a
/// valid "fabricated".
class PlausibilityVerdictObject {
  static const int _kHeader =
      1 + 1 + 32 + 32 + 32 + 32 + 2 + 4 + 1 + 1 + 1;
  static const int _kFabricated = 1;
  static const int _kPlausible = 2;

  final Uint8List bytes;
  final Uint8List caseId;
  final Uint8List caseHash;
  final Uint8List appeal;
  final Uint8List channelId;
  final String language;
  final int day;
  final int jurySize;

  /// `true`: "fabricated" (the appeal succeeded); `false`: "plausible".
  final bool fabricated;

  /// "Fabricated": the carried approvals; "plausible" with proof: the
  /// carried NO votes; ascending by key image. Empty for "plausible" after
  /// the deadline.
  final List<JuryVote> votes;

  PlausibilityVerdictObject._(
      this.bytes,
      this.caseId,
      this.caseHash,
      this.appeal,
      this.channelId,
      this.language,
      this.day,
      this.jurySize,
      this.fabricated,
      this.votes);

  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.csam, bytes);

  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  /// "2/3 of the nominal jury size, rounded up" (§16.4, §16.6 "Quorum and
  /// procedure").
  static int quorumOf(int jurySize) => (2 * jurySize + 2) ~/ 3;

  /// How many NO votes a "plausible" with proof carries for [jurySize]
  /// (the smallest number with `jurySize − no < quorum`).
  static int proofCountOf(int jurySize) =>
      SeatState.closureProofCountOf(jurySize, quorumOf(jurySize));

  /// "Plausible" that carries the proof that the quorum can no longer be
  /// reached: it counts at once once that proof verifies (F-39 a).
  bool get proven => !fabricated && votes.isNotEmpty;

  int get highestRound =>
      votes.fold(0, (m, v) => v.juryRound > m ? v.juryRound : m);

  /// The key images in carried order (precedence of two "fabricated"
  /// objects of one case: the smaller sequence, as `verdictPrecedes`).
  Uint8List get keyImages {
    final b = BytesBuilder(copy: false);
    for (final v in votes) {
      b.add(v.keyImage);
    }
    return b.toBytes();
  }

  /// Assembles the verdict of [c] from the seat state [seats] over the
  /// view [ref] (`plausibilityCaseRef`). "Fabricated" when the approvals
  /// reached the quorum — exactly `quorum` of them, the smallest key
  /// images; "plausible" with proof at once when the quorum can no longer
  /// be reached ([SeatState.closureVotes], collection S444 30f "F-39 a");
  /// "plausible" without votes when the procedure ended without the quorum
  /// and the procedural deadline has passed (§16.4 "Precedence": a result
  /// without the measure only after the deadline). `null` while it runs.
  static PlausibilityVerdictObject? assemble({
    required PlausibilityCase c,
    required JuryCaseRef ref,
    required SeatState seats,
  }) {
    if (_hex(ref.caseId) != _hex(c.roundZeroHash) ||
        _hex(ref.reportId) != _hex(c.appeal) ||
        ref.consequence != kPlausibilityConsequence ||
        ref.jurySize != c.jurySize) {
      throw ArgumentError('the case view is not of this plausibility case');
    }
    final bool fabricated;
    final List<JuryVote> votes;
    final Uint8List caseHash;
    switch (seats.outcome) {
      case CaseOutcome.approved:
        votes = [for (final h in seats.verdictVotes) h.vote];
        if (votes.length != quorumOf(c.jurySize)) return null;
        final top = votes.fold(0, (m, v) => v.juryRound > m ? v.juryRound : m);
        if (top >= c.rounds.length) return null;
        fabricated = true;
        caseHash = c.hashOfRound(top);
      case CaseOutcome.exhausted || CaseOutcome.deadlineExpired:
        if (seats.atMinute >= seats.closurePlaceableAtMinute) {
          fabricated = false;
          votes = const [];
          caseHash = c.roundZeroHash;
        } else if (seats.outcome == CaseOutcome.exhausted &&
            seats.quorumUnreachable) {
          votes = [for (final h in seats.closureVotes) h.vote];
          if (votes.length != proofCountOf(c.jurySize)) return null;
          final top =
              votes.fold(0, (m, v) => v.juryRound > m ? v.juryRound : m);
          if (top >= c.rounds.length) return null;
          fabricated = false;
          caseHash = c.hashOfRound(top);
        } else {
          return null;
        }
      default:
        return null;
    }
    final w = _Writer()
      ..u8(kCsamObjectVersion)
      ..u8(CsamObjectType.plausibilityVerdict.code)
      ..fixed(c.roundZeroHash, 32)
      ..fixed(caseHash, 32)
      ..fixed(c.appeal, 32)
      ..fixed(c.channelId, 32)
      ..language(c.language)
      ..u32(c.day)
      ..u8(c.jurySize)
      ..u8(fabricated ? _kFabricated : _kPlausible)
      ..u8(votes.length);
    for (final v in votes) {
      w
        ..u16(v.bytes.length)
        ..raw(v.bytes);
    }
    return parse(w.done());
  }

  /// Reads [body] structurally (no ring signatures); `null` for anything
  /// that is not a canonical version-1 plausibility verdict.
  static PlausibilityVerdictObject? parse(Uint8List body) => _guard(() {
        if (body.length < _kHeader) return null;
        final r = _Reader(body);
        if (r.u8() != kCsamObjectVersion) return null;
        if (CsamObjectType.of(r.u8()) != CsamObjectType.plausibilityVerdict) {
          return null;
        }
        final caseId = r.bytes(32);
        final caseHash = r.bytes(32);
        final appeal = r.bytes(32);
        final channelId = r.bytes(32);
        final language = r.language();
        final day = r.u32();
        final jurySize = r.u8();
        if (jurySize < JuryVote.kMinRing || jurySize > JuryVote.kMaxRing) {
          return null;
        }
        final result = r.u8();
        if (result != _kFabricated && result != _kPlausible) return null;
        final fabricated = result == _kFabricated;
        final count = r.u8();
        if (fabricated
            ? count != quorumOf(jurySize)
            : count != 0 && count != proofCountOf(jurySize)) {
          return null;
        }
        if (!fabricated && count == 0 && _hex(caseHash) != _hex(caseId)) {
          return null;
        }
        final want = fabricated ? VoteChoice.approve : VoteChoice.reject;
        final votes = <JuryVote>[];
        for (var i = 0; i < count; i++) {
          final v = JuryVote.parse(r.bytes(r.u16()));
          if (v == null || v.choice != want) return null;
          if (_hex(v.caseId) != _hex(caseId)) return null;
          if (votes.isNotEmpty &&
              compareBytes(votes.last.keyImage, v.keyImage) >= 0) {
            return null;
          }
          votes.add(v);
        }
        if (!r.done) return null;
        return PlausibilityVerdictObject._(
            Uint8List.fromList(body),
            caseId,
            caseHash,
            appeal,
            channelId,
            language,
            day,
            jurySize,
            fabricated,
            List.unmodifiable(votes));
      });

  /// The full check against the case [c] and its view [ref]: same case
  /// (round-0 hash), same appeal, the copies equal the case, the case hash
  /// is the case after [highestRound], and every carried vote — the
  /// approvals of "fabricated", the NO votes of "plausible" with proof —
  /// verifies against the draw of its round. `null`: valid. Whether a
  /// "plausible" without votes lies after the procedural deadline is a
  /// matter of its age (`csam_procedure.dart`), not of its content. The
  /// declared limit of `Verdict.verify` holds here too: a vote's juror
  /// timeout and a replacement of its juror need the votes' ages.
  String? verify(PlausibilityCase c, JuryCaseRef ref) {
    if (_hex(caseId) != _hex(c.roundZeroHash) ||
        _hex(ref.caseId) != _hex(caseId)) {
      return 'names another case';
    }
    if (_hex(appeal) != _hex(c.appeal) ||
        _hex(ref.reportId) != _hex(appeal) ||
        ref.consequence != kPlausibilityConsequence) {
      return 'names another appeal';
    }
    if (_hex(channelId) != _hex(c.channelId) ||
        language != c.language ||
        day != c.day ||
        jurySize != c.jurySize ||
        ref.jurySize != c.jurySize ||
        ref.rounds.length != c.rounds.length) {
      return 'copies differ from the case';
    }
    if (votes.isEmpty) return null;
    if (highestRound >= c.rounds.length) return 'case lacks the round';
    if (_hex(caseHash) != _hex(c.hashOfRound(highestRound))) {
      return 'case hash differs';
    }
    for (final v in votes) {
      final round = ref.round(v.juryRound);
      if (round == null ||
          {for (final pk in round.ring) _hex(pk)}.length != round.ring.length) {
        return 'vote not valid';
      }
      if (v.verify(ref) != VoteCheck.valid) return 'vote not valid';
    }
    return null;
  }
}

String _hex(Uint8List b) => bytesToHex(b);

/// The type of a body of kind [ModerationKind.csam], `null` if none.
CsamObjectType? csamTypeOf(Uint8List body) =>
    body.length < 2 || body[0] != kCsamObjectVersion
        ? null
        : CsamObjectType.of(body[1]);

/// The holder's check of kind [ModerationKind.csam]
/// (`ModerationStore.setCheck`). Every type belongs to the channel's
/// language. Refused is only what fails whatever else is fetched — a
/// refusal puts the identifier into the rejected set for good (§16.0
/// "Rejected identifiers"), as B7/B8 decide for the vote and the verdict:
/// - temp-hide object and quorum proof: the shape, and every named report
///   this device holds ([reading]); a missing report is no refusal (F-34
///   a), and neither are the order by age and the qualification of the
///   reporters, which rest on the attestations and registrations this
///   holder has (the full check, [checkCsamQuorumObject], decides whether
///   the object counts);
/// - plausibility case: structurally, and by [caseRefusal] what its bytes
///   alone decide — size, carried directory entry, draw
///   (`plausibilityDrawRefusal`, `csam_procedure.dart`, which this file
///   cannot import); against the appeal it names it is checked by
///   `checkPlausibilityCase` when that appeal is held;
/// - plausibility verdict: whole when [caseLookup] gives the case it names
///   (by its round-0 hash) and that case records every round a carried
///   vote names; structurally otherwise.
ModerationCheck csamCheck({
  CsamReading? reading,
  String? Function(PlausibilityCase c)? caseRefusal,
  ({PlausibilityCase c, JuryCaseRef ref})? Function(Uint8List caseId)?
      caseLookup,
}) =>
    (Uint8List body) {
      switch (csamTypeOf(body)) {
        case CsamObjectType.tempHide:
        case CsamObjectType.quorumProof:
          final o = CsamQuorumObject.parse(body);
          if (o == null) {
            return const ModerationCheckResult.refused('malformed CSAM object');
          }
          final shape = _quorumObjectShape(o);
          if (shape != null) return ModerationCheckResult.refused(shape);
          if (reading != null) {
            final r = _checkQuorumObject(o, reading.report);
            if (r.status == CsamProofStatus.refused) {
              return ModerationCheckResult.refused(r.refusal!);
            }
          }
          return ModerationCheckResult.valid(languages: [o.language]);
        case CsamObjectType.plausibilityVerdict:
          final v = PlausibilityVerdictObject.parse(body);
          if (v == null) {
            return const ModerationCheckResult.refused(
                'plausibility verdict not valid');
          }
          final held = caseLookup?.call(v.caseId);
          if (held != null &&
              (v.votes.isEmpty || v.highestRound < held.c.rounds.length)) {
            final why = v.verify(held.c, held.ref);
            if (why != null) {
              return ModerationCheckResult.refused('plausibility verdict: $why');
            }
          }
          return ModerationCheckResult.valid(languages: [v.language]);
        case CsamObjectType.appeal:
          final a = CsamAppeal.parse(body);
          if (a == null || !a.verify()) {
            return const ModerationCheckResult.refused('appeal not valid');
          }
          return ModerationCheckResult.valid(languages: [a.language]);
        case CsamObjectType.plausibilityCase:
          final p = PlausibilityCase.parse(body);
          if (p == null ||
              !CaseRules.plausibleJurySize(p.jurySize) ||
              p.rounds.first.drawn.length != p.jurySize) {
            return const ModerationCheckResult.refused(
                'plausibility case not valid');
          }
          final why = caseRefusal?.call(p);
          if (why != null) {
            return ModerationCheckResult.refused('plausibility case: $why');
          }
          return ModerationCheckResult.valid(languages: [p.language]);
        case null:
          return const ModerationCheckResult.refused('malformed CSAM object');
      }
    };

T? _guard<T>(T? Function() f) {
  try {
    return f();
  } on RangeError {
    return null;
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
}

bool _strictlyAscending(List<Uint8List> xs) {
  for (var i = 1; i < xs.length; i++) {
    if (compareBytes(xs[i - 1], xs[i]) >= 0) return false;
  }
  return true;
}

class _Writer {
  final BytesBuilder _b = BytesBuilder(copy: false);

  void u8(int v) {
    if (v < 0 || v > 0xFF) throw ArgumentError.value(v, 'u8');
    _b.addByte(v);
  }

  void u16(int v) {
    if (v < 0 || v > 0xFFFF) throw ArgumentError.value(v, 'u16');
    _b
      ..addByte(v >> 8)
      ..addByte(v & 0xFF);
  }

  void u32(int v) {
    if (v < 0 || v > 0xFFFFFFFF) throw ArgumentError.value(v, 'u32');
    _b.add((ByteData(4)..setUint32(0, v)).buffer.asUint8List());
  }

  void raw(Uint8List v) => _b.add(v);

  void fixed(Uint8List v, int length) {
    if (v.length != length) throw ArgumentError('expected $length B');
    _b.add(v);
  }

  void language(String l) {
    if (!RegExp(r'^[a-z]{2}$').hasMatch(l)) {
      throw ArgumentError.value(l, 'language');
    }
    _b.add(l.codeUnits);
  }

  Uint8List done() => _b.toBytes();
}

class _Reader {
  final Uint8List data;
  int _o = 0;

  _Reader(this.data);

  bool get done => _o == data.length;

  void _need(int n) {
    if (_o + n > data.length) throw RangeError('CSAM object truncated');
  }

  int u8() {
    _need(1);
    return data[_o++];
  }

  int u16() {
    _need(2);
    final v = (data[_o] << 8) | data[_o + 1];
    _o += 2;
    return v;
  }

  int u32() {
    _need(4);
    final v = ByteData.sublistView(data, _o, _o + 4).getUint32(0);
    _o += 4;
    return v;
  }

  Uint8List bytes(int n) {
    _need(n);
    final v = Uint8List.fromList(Uint8List.sublistView(data, _o, _o + n));
    _o += n;
    return v;
  }

  String language() {
    final l = String.fromCharCodes(bytes(2));
    if (!RegExp(r'^[a-z]{2}$').hasMatch(l)) {
      throw const FormatException('language');
    }
    return l;
  }
}
