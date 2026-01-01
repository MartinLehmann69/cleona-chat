/// The end of a jury procedure: the verdict with its proof and the closure
/// object "without result" (v4_2 §16.4 "Verdict", "Verdict cryptography",
/// "Canonical form", "Precedence", "Voting and replacement" — "Procedure
/// duration"; §16.0 kinds "verdict" and "closure" of channel 3). Moderation
/// block B8, S443.
///
/// This file is a checked library only: objects, encoding, assembly, check,
/// precedence. It sends nothing, starts no timer and reads no clock
/// (CLAUDE.md rule 5): every minute is handed in by the event that asks.
/// What a verdict does to the channel (NSFW, badge, tombstone) is
/// `consequences.dart`.
///
/// ── THE VERDICT (format version 1, the body inside the frame of kind 7) ───
///
/// ```
/// version (1) = 1
/// caseId (32)        the procedure as the votes name it (JuryCaseRef.caseId)
/// caseHash (32)      SHA-256 of the framed case as it stood after the
///                    highest round a carried vote was cast in
/// channelId (32)     the channel whose directory entry the verdict names
/// language (2)       the channel's language (a verdict is language-bound)
/// category (1)       ReportCategory index, never CSAM (§16.6)
/// consequence (1)    JuryConsequence index of the category, never noAction
/// day (4, BE)        the selection period of the case
/// jurySize (1)       nominal, 5..11, from the case
/// count (1)          = quorum(jurySize)
/// votes: count × ( len (2, BE) | vote body (jury_vote.dart) )
///                    approvals only, strictly ascending by key image
/// ```
///
/// Canonical form (§16.4): exactly `quorum` votes — the approvals with the
/// smallest key images, ascending. Every field is a function of the case and
/// of the votes the seat ledger counts, so two assemblers holding the same
/// produce bit-identical verdicts. Channel, language, category, consequence
/// and day are copies of the case: a phone that holds verdicts of its
/// languages but not the case can sort and show them; the full check needs
/// the case (the ring of every round is the case's draw).
///
/// ── THE CLOSURE (kind 8, two forms) ───────────────────────────────────────
///
/// ```
/// form 1 — after the deadline, no proof (format version 1):
///   version (1) = 1 | caseId (32) | channelId (32) | language (2) |
///   category (1) | day (4, BE)
///
/// form 2 — the quorum can no longer be reached, with proof (version 2):
///   version (1) = 2 | caseId (32) | channelId (32) | language (2) |
///   category (1) | day (4, BE)
///   caseHash (32)      SHA-256 of the framed case as it stood after the
///                      highest round a carried vote was cast in
///   jurySize (1)       nominal, 5..11, from the case
///   count (1)          = jurySize − quorum(jurySize) + 1
///   votes: count × ( len (2, BE) | vote body (jury_vote.dart) )
///                      NO votes only, strictly ascending by key image
/// ```
///
/// Form 1 has no vote state and no reason byte: two holders may disagree
/// whether the case ran out of seats or out of time, the closure must still
/// be one object. It may only be placed after the procedural deadline, and
/// it counts only if its age says so ([closureEffective]).
///
/// Form 2 (collection S444 30a "F-2 b", a consequence of owner S444 E-13
/// "F-32 … 2 b"; §16.4 "Canonical form" as amended by the S444 template,
/// S-14): once the quorum can no longer be reached the case is closed at
/// once, and its closure may be placed at once. It carries its proof as a
/// verdict does — exactly `jurySize − quorum + 1` NO votes of distinct key
/// images, the ones with the smallest key images (of one key image the NO
/// with the smaller vote hash), ascending by key image —, so two
/// assemblers holding the same votes produce the same bytes. A NO is final
/// here (owner S444 E-16 "F-36 a", [SeatState.finalRejections]). It counts
/// before the deadline only once these votes verify against the rings of
/// their rounds ([Closure.verify], [checkClosureWithCase]); after the
/// deadline it counts as form 1 does.
///
/// ── NAMING A PROCEDURE (owner S444 E-12 F-22 a) ───────────────────────────
///
/// One procedure keeps one name over all its replacement rounds: the case id
/// (`juryId` of the core hash, the key-image context of the votes) is the
/// round-0 hash of the case, and `reportId` is the SHA-256 over the carried
/// report set ([CaseNaming.standard]). Owner S444 E-12, verbatim: "F-22 a".
///
/// ── A DEVICE THAT DOES NOT HOLD THE CASE (owner S444 E-14 F-33 a) ─────────
///
/// A phone holds the verdicts of its languages but a case only when it was
/// drawn (§16.0 "Holders"). It does not take a verdict on its structure
/// alone: when a verdict of its language arrives it fetches the case the
/// verdict names and checks the verdict whole ([checkVerdictWithCase]).
/// Owner S444 E-14, verbatim: "F33 a". The fetch itself is the attachment
/// (S443 E-2), not this file.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/case_assembly.dart'
    show CaseReading, checkCase;
import 'package:cleona/core/moderation/case_file.dart';
import 'package:cleona/core/moderation/jury_vote.dart';
import 'package:cleona/core/moderation/moderation_config.dart'
    show ReportCategory, JuryConsequence, consequenceForCategory;
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;
import 'package:cleona/core/moderation/registration.dart'
    show SelectionPeriods;
import 'package:cleona/core/moderation/seat_ledger.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;

// ── Naming a case ─────────────────────────────────────────────────────────

/// How a case is named in the votes and in the verdict core hash (§16.4 "a
/// vote names the case it was cast in", "Key-Image deterministic from
/// (sk_pseudonym, fallId)", "juryId ‖ channelId ‖ reportId").
class CaseNaming {
  /// The 32 B procedure id (`JuryCaseRef.caseId`, key-image context).
  final Uint8List Function(CaseFile c) caseId;

  /// The 32 B `reportId` of the core hash.
  final Uint8List Function(CaseFile c) reportId;

  const CaseNaming({required this.caseId, required this.reportId});

  /// The rule (owner S444 E-12 "F-22 a"): the case id is the round-0 hash —
  /// the same over every replacement round, so a juror drawn in two rounds
  /// carries one key image — and `reportId` is the hash over the carried
  /// report set ([reportSetId]).
  static const CaseNaming standard =
      CaseNaming(caseId: _roundZero, reportId: reportSetId);

  static Uint8List _roundZero(CaseFile c) => c.roundZeroHash;
}

/// SHA-256 over the hashes of the carried reports, ascending bytewise.
Uint8List reportSetId(CaseFile c) {
  final hashes = [for (final r in c.reports) r.hash]..sort(compareBytes);
  final b = BytesBuilder(copy: false);
  for (final h in hashes) {
    b.add(h);
  }
  return SodiumFFI().sha256(b.toBytes());
}

/// The consequence of the case's category (§16.4 table of categories);
/// `null` for CSAM (§16.6) or an unknown category.
JuryConsequence? consequenceOfCategory(int category) {
  if (category < 0 || category >= ReportCategory.values.length) return null;
  final c = consequenceForCategory(ReportCategory.values[category]);
  return c == JuryConsequence.noAction ? null : c;
}

/// The view of the vote and the seat ledger on [c] (B7's [JuryCaseRef]).
/// [caseStartMinute] is the age of the case, [roundStartMinutes] the age of
/// the object that starts each round — the case for round 0, its case head
/// otherwise (§16.4 "Every period … counts from the age").
JuryCaseRef caseRefOf(
  CaseFile c, {
  required int caseStartMinute,
  required List<int> roundStartMinutes,
  CaseNaming naming = CaseNaming.standard,
}) {
  if (roundStartMinutes.length != c.rounds.length) {
    throw ArgumentError('one start minute per round of the case');
  }
  final consequence = consequenceOfCategory(c.category);
  if (consequence == null) {
    throw ArgumentError('category ${c.category} has no jury consequence');
  }
  return JuryCaseRef(
    caseId: naming.caseId(c),
    channelId: c.channelId,
    reportId: naming.reportId(c),
    consequence: consequence.index,
    day: c.day,
    jurySize: c.jurySize,
    caseStartMinute: caseStartMinute,
    rounds: [
      for (var r = 0; r < c.rounds.length; r++)
        JuryRoundRef(
            juryRound: r, ring: c.ringOf(r), startMinute: roundStartMinutes[r]),
    ],
  );
}

/// What a checker holds of a case: the object and its view.
typedef HeldCase = ({CaseFile file, JuryCaseRef ref});

// ── The verdict ───────────────────────────────────────────────────────────

/// Why a verdict is not taken.
enum VerdictCheck {
  valid,

  /// Not a canonical version-1 verdict.
  malformed,

  /// The verdict names another procedure.
  otherCase,

  /// Channel, language, category, day, jury size or case hash differ from
  /// the case — or the case has fewer rounds than a carried vote names.
  caseMismatch,

  /// A carried vote does not verify against the draw of its round, or a
  /// ring holds a pseudonym twice.
  badVote,
}

class Verdict {
  static const int kVersion = 1;
  static const int _kHeader = 1 + 32 + 32 + 32 + 2 + 1 + 1 + 4 + 1 + 1;

  /// The body as carried in the frame.
  final Uint8List bytes;
  final Uint8List caseId;
  final Uint8List caseHash;
  final Uint8List channelId;
  final String language;
  final int category;
  final JuryConsequence consequence;
  final int day;
  final int jurySize;

  /// The carried approvals, ascending by key image.
  final List<JuryVote> votes;

  Verdict._(this.bytes, this.caseId, this.caseHash, this.channelId,
      this.language, this.category, this.consequence, this.day, this.jurySize,
      this.votes);

  /// The framed object — what is held, named and hashed (§16.0).
  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.verdict, bytes);

  /// SHA-256 of the framed verdict (the tombstone names verdicts by it).
  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  /// "2/3 of the nominal jury size, rounded up" (§16.4 table "Quorum").
  static int quorumOf(int jurySize) => (2 * jurySize + 2) ~/ 3;

  /// The highest round a carried vote was cast in.
  int get highestRound =>
      votes.fold(0, (m, v) => v.juryRound > m ? v.juryRound : m);

  /// The key images in carried order — the precedence of two verdicts of
  /// one procedure ([verdictPrecedes]).
  Uint8List get keyImages {
    final b = BytesBuilder(copy: false);
    for (final v in votes) {
      b.add(v.keyImage);
    }
    return b.toBytes();
  }

  /// Assembles the verdict of [held] from the seat state [seats] (B7
  /// `evaluateSeats` over the votes this device holds). `null` unless the
  /// approvals reach the quorum. Any holder of the votes may assemble it;
  /// two holders with the same votes produce the same bytes (§16.4
  /// "Canonical form").
  static Verdict? assemble({required HeldCase held, required SeatState seats}) {
    final c = held.file;
    final ref = held.ref;
    if (seats.outcome != CaseOutcome.approved) return null;
    final votes = [for (final h in seats.verdictVotes) h.vote];
    if (votes.length != ref.quorum) return null;
    if (!_sameBytes(ref.channelId, c.channelId) || ref.jurySize != c.jurySize) {
      throw ArgumentError('the case view is not of this case');
    }
    final consequence = consequenceOfCategory(c.category);
    if (consequence == null) return null;
    final top = votes.fold(0, (m, v) => v.juryRound > m ? v.juryRound : m);
    if (top >= c.rounds.length) return null;
    final w = BytesBuilder(copy: false)
      ..addByte(kVersion)
      ..add(ref.caseId)
      ..add(c.hashOfRound(top))
      ..add(c.channelId)
      ..add(Uint8List.fromList(c.language.codeUnits))
      ..addByte(c.category)
      ..addByte(consequence.index)
      ..add(_u32(c.day))
      ..addByte(c.jurySize)
      ..addByte(votes.length);
    for (final v in votes) {
      w
        ..addByte(v.bytes.length >> 8)
        ..addByte(v.bytes.length & 0xFF)
        ..add(v.bytes);
    }
    return parse(w.toBytes());
  }

  /// Reads [body] structurally (no ring signatures); `null` for anything
  /// that is not a canonical version-1 verdict.
  static Verdict? parse(Uint8List body) {
    if (body.length < _kHeader || body[0] != kVersion) return null;
    final copy = Uint8List.fromList(body);
    final language = String.fromCharCodes(copy, 97, 99);
    if (!_isLanguage(language)) return null;
    final category = copy[99];
    final consequence = consequenceOfCategory(category);
    if (consequence == null || copy[100] != consequence.index) return null;
    final day = ByteData.sublistView(copy, 101, 105).getUint32(0);
    final jurySize = copy[105];
    if (jurySize < JuryVote.kMinRing || jurySize > JuryVote.kMaxRing) {
      return null;
    }
    final count = copy[106];
    if (count != quorumOf(jurySize)) return null;
    final caseId = Uint8List.sublistView(copy, 1, 33);
    final votes = <JuryVote>[];
    var o = _kHeader;
    for (var i = 0; i < count; i++) {
      if (o + 2 > copy.length) return null;
      final len = (copy[o] << 8) | copy[o + 1];
      o += 2;
      if (o + len > copy.length) return null;
      final v = JuryVote.parse(Uint8List.sublistView(copy, o, o + len));
      o += len;
      if (v == null || v.choice != VoteChoice.approve) return null;
      if (!_sameBytes(v.caseId, caseId)) return null;
      if (votes.isNotEmpty &&
          compareBytes(votes.last.keyImage, v.keyImage) >= 0) {
        return null;
      }
      votes.add(v);
    }
    if (o != copy.length) return null;
    return Verdict._(
        copy,
        caseId,
        Uint8List.sublistView(copy, 33, 65),
        Uint8List.sublistView(copy, 65, 97),
        language,
        category,
        consequence,
        day,
        jurySize,
        List.unmodifiable(votes));
  }

  /// The full check against the case: same procedure, the copies equal the
  /// case, the case hash is the case after [highestRound], and every carried
  /// approval verifies against the draw of its round (§16.4 "The quorum of
  /// ring signatures against the selection fixed in the case forms the
  /// verdict proof").
  ///
  /// Not checked here, a declared limit (report S443-BAU-B8): whether a
  /// carried vote fell inside its juror timeout and the procedural deadline
  /// — that needs the votes' ages, which differ per holder (§16.0 "The
  /// attestation"); the seat ledger applies them when it assembles.
  VerdictCheck verify(HeldCase held) {
    final c = held.file;
    final ref = held.ref;
    if (!_sameBytes(caseId, ref.caseId)) return VerdictCheck.otherCase;
    if (!_sameBytes(channelId, c.channelId) ||
        !_sameBytes(ref.channelId, c.channelId) ||
        language != c.language ||
        category != c.category ||
        day != c.day ||
        jurySize != c.jurySize ||
        ref.jurySize != c.jurySize ||
        ref.rounds.length != c.rounds.length ||
        highestRound >= c.rounds.length ||
        !_sameBytes(caseHash, c.hashOfRound(highestRound))) {
      return VerdictCheck.caseMismatch;
    }
    for (final v in votes) {
      final round = ref.round(v.juryRound);
      if (round == null || !_distinct(round.ring)) return VerdictCheck.badVote;
      if (v.verify(ref) != VoteCheck.valid) return VerdictCheck.badVote;
    }
    return VerdictCheck.valid;
  }
}

/// Of two valid verdicts of one procedure, whether [a] holds: the smaller
/// key-image sequence (§16.4 "the ones with the smallest key images"), then
/// the smaller hash. Two holders with different vote sets may assemble two
/// verdicts; this order keeps one.
bool verdictPrecedes(Verdict a, Verdict b) {
  final byImages = compareBytes(a.keyImages, b.keyImages);
  if (byImages != 0) return byImages < 0;
  return compareBytes(a.hash, b.hash) <= 0;
}

/// The check of kind "verdict" for the holdings (`ModerationStore.setCheck`).
/// The result names the channel's language (a verdict is language-bound).
/// When [caseLookup] gives the case and it records every round a carried
/// vote names, the verdict is checked whole and refused if it fails; else
/// structurally only — refusing a possibly valid verdict would put it into
/// the rejected set for good (§16.0 "Rejected identifiers").
ModerationCheck verdictCheck({HeldCase? Function(Uint8List caseId)? caseLookup}) {
  return (Uint8List body) {
    final v = Verdict.parse(body);
    if (v == null) return const ModerationCheckResult.refused('malformed verdict');
    final held = caseLookup?.call(v.caseId);
    if (held != null && v.highestRound < held.file.rounds.length) {
      final r = v.verify(held);
      if (r != VerdictCheck.valid) {
        return ModerationCheckResult.refused('verdict: ${r.name}');
      }
    }
    return ModerationCheckResult.valid(languages: [v.language]);
  };
}

// ── A verdict with a fetched case (owner S444 E-14 F-33 a) ────────────────

/// What [checkVerdictWithCase] says about a verdict.
enum VerdictWithCase {
  /// The verdict and the case it names hold together: it may be taken.
  valid,

  /// The verdict is wrong — malformed, its case is no valid case, or its
  /// votes do not prove it against that case. [VerdictWithCaseResult.reason]
  /// says why.
  invalid,

  /// The case the verdict names is not at hand: nothing fetched, or the
  /// object fetched is not that case. Says nothing about the verdict; a
  /// device keeps it unapplied until a fetch brings the case.
  caseMissing,
}

class VerdictWithCaseResult {
  final VerdictWithCase outcome;
  final String? reason;
  const VerdictWithCaseResult._(this.outcome, this.reason);

  static const VerdictWithCaseResult valid =
      VerdictWithCaseResult._(VerdictWithCase.valid, null);
  const VerdictWithCaseResult.invalid(String why)
      : this._(VerdictWithCase.invalid, why);
  const VerdictWithCaseResult.caseMissing(String why)
      : this._(VerdictWithCase.caseMissing, why);

  bool get isValid => outcome == VerdictWithCase.valid;
}

/// The check of a verdict by a device that does not hold its case (§16.0
/// "Holders": a phone holds a case only once drawn; owner S444 E-14 F-33 a):
/// [verdictBody] is the verdict as held (the body of kind 7), [fetchedCase]
/// the object the device fetched for it — the framed case of kind 5 as a
/// holder handed it out, `null` if nothing came.
///
/// Checked whole, nothing taken on trust:
///   * the fetched object is the case the verdict names: same procedure
///     (round-0 hash = case id, [CaseNaming.standard]) and, after the
///     highest round a carried vote names, exactly the verdict's case hash;
///     anything else is [VerdictWithCase.caseMissing], never a refusal of
///     the verdict — a wrong answer of one holder must not condemn it;
///   * the case itself is valid ([checkCase] with [reading] — reports,
///     their order and ages, `day`, evidence, the drawn jurors with their
///     inclusion proofs, nearest-first);
///   * the verdict against that case ([Verdict.verify]): copies of the case,
///     the quorum of the nominal jury size, every approval a ring signature
///     over the core hash `juryId ‖ channelId ‖ reportId ‖ vote ‖
///     consequence ‖ day ‖ juryRound` against the ring of its round, key
///     images strictly ascending (the canonical sequence, [Verdict.parse]).
///
/// The same declared limit as [Verdict.verify]: whether a carried vote fell
/// inside its juror timeout needs the votes' ages, which a device without
/// the votes does not have. Nothing is fetched or sent here (S443 E-2).
VerdictWithCaseResult checkVerdictWithCase({
  required Uint8List verdictBody,
  required Uint8List? fetchedCase,
  required CaseReading reading,
  SelectionPeriods? periods,
}) {
  final v = Verdict.parse(verdictBody);
  if (v == null) return const VerdictWithCaseResult.invalid('malformed verdict');
  return _checkWithFetchedCase(
      what: 'verdict',
      caseId: v.caseId,
      highestRound: v.highestRound,
      caseHash: v.caseHash,
      fetchedCase: fetchedCase,
      reading: reading,
      periods: periods,
      verify: v.verify);
}

/// The part of [checkVerdictWithCase] and [checkClosureWithCase] that
/// does not depend on the object: the fetched case is the one named, it is
/// valid, and [verify] holds against it.
VerdictWithCaseResult _checkWithFetchedCase({
  required String what,
  required Uint8List caseId,
  required int highestRound,
  required Uint8List caseHash,
  required Uint8List? fetchedCase,
  required CaseReading reading,
  required SelectionPeriods? periods,
  required VerdictCheck Function(HeldCase held) verify,
}) {
  if (fetchedCase == null) {
    return const VerdictWithCaseResult.caseMissing('no case fetched');
  }
  final o = ModerationObject.parse(fetchedCase);
  final c = (o == null || o.kind != ModerationKind.caseFile)
      ? null
      : CaseFile.parse(o.body);
  if (c == null) {
    return const VerdictWithCaseResult.caseMissing('the fetched object is no case');
  }
  if (!_sameBytes(CaseNaming.standard.caseId(c), caseId) ||
      highestRound >= c.rounds.length ||
      !_sameBytes(c.hashOfRound(highestRound), caseHash)) {
    return VerdictWithCaseResult.caseMissing(
        'the fetched case is not the one the $what names');
  }
  final refusal = checkCase(o!.body, reading: reading, periods: periods);
  if (refusal != null) return VerdictWithCaseResult.invalid('case: $refusal');
  if (consequenceOfCategory(c.category) == null) {
    return const VerdictWithCaseResult.invalid('case category has no verdict');
  }
  // The rings and the core hash do not depend on minutes; the start minutes
  // only feed the seat ledger, which this check does not run.
  final held = (
    file: c,
    ref: caseRefOf(c,
        caseStartMinute: 0,
        roundStartMinutes: List.filled(c.rounds.length, 0),
        naming: CaseNaming.standard),
  );
  final r = verify(held);
  return r == VerdictCheck.valid
      ? VerdictWithCaseResult.valid
      : VerdictWithCaseResult.invalid('$what: ${r.name}');
}

// ── The closure ───────────────────────────────────────────────────────────

class Closure {
  /// Form byte 1: after the deadline, no proof. The first byte tells the two
  /// current forms of one object apart (both written today, owner S444 E-13
  /// F-32 (2) b) — it is no format version and no older reader is served.
  static const int kFormPlain = 1;

  /// Form byte 2: the quorum can no longer be reached, NO votes as proof.
  static const int kFormProven = 2;

  static const int _kLength = 1 + 32 + 32 + 2 + 1 + 4;
  static const int _kProvenHeader = _kLength + 32 + 1 + 1;

  final Uint8List bytes;
  final Uint8List caseId;
  final Uint8List channelId;
  final String language;
  final int category;
  final int day;

  /// Form 2 only (`null` in form 1): the case hash after [highestRound].
  final Uint8List? caseHash;

  /// Form 2 only (0 in form 1): the nominal jury size.
  final int jurySize;

  /// Form 2: the carried NO votes, ascending by key image; empty in form 1.
  final List<JuryVote> votes;

  Closure._(this.bytes, this.caseId, this.channelId, this.language,
      this.category, this.day, this.caseHash, this.jurySize, this.votes);

  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.closure, bytes);

  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  /// Form 2: the closure carries the proof that the quorum can no longer be
  /// reached and may count before the deadline.
  bool get proven => votes.isNotEmpty;

  /// How many NO votes form 2 carries for [jurySize].
  static int proofCountOf(int jurySize) =>
      SeatState.closureProofCountOf(jurySize, Verdict.quorumOf(jurySize));

  /// The highest round a carried vote was cast in (0 in form 1).
  int get highestRound =>
      votes.fold(0, (m, v) => v.juryRound > m ? v.juryRound : m);

  /// The closure of [held] "without result", or `null` while none may be
  /// placed:
  ///   * the quorum can no longer be reached ([SeatState.quorumUnreachable],
  ///     outcome exhausted): form 2 at once, carrying
  ///     [SeatState.closureVotes] (collection S444 30a "F-2 b");
  ///   * the procedural deadline has passed without the quorum (B7
  ///     `CaseOutcome.deadlineExpired`, `seats.atMinute ≥
  ///     seats.closurePlaceableAtMinute`): form 1, without votes, as before.
  /// An exhausted case whose quorum could still be reached (fewer than 5
  /// open seats, nobody left to vote) is closed too, but its closure is
  /// placed only from the deadline on (§16.4 "Precedence").
  static Closure? place({required HeldCase held, required SeatState seats}) {
    final c = held.file;
    final List<JuryVote> votes;
    if (seats.outcome == CaseOutcome.deadlineExpired &&
        seats.atMinute >= seats.closurePlaceableAtMinute) {
      votes = const [];
    } else if (seats.outcome == CaseOutcome.exhausted &&
        seats.quorumUnreachable) {
      votes = [for (final h in seats.closureVotes) h.vote];
      if (votes.length != proofCountOf(c.jurySize)) return null;
      if (held.ref.jurySize != c.jurySize) {
        throw ArgumentError('the case view is not of this case');
      }
    } else {
      return null;
    }
    final top = votes.fold(0, (m, v) => v.juryRound > m ? v.juryRound : m);
    if (votes.isNotEmpty && top >= c.rounds.length) return null;
    final w = BytesBuilder(copy: false)
      ..addByte(votes.isEmpty ? kFormPlain : kFormProven)
      ..add(held.ref.caseId)
      ..add(c.channelId)
      ..add(Uint8List.fromList(c.language.codeUnits))
      ..addByte(c.category)
      ..add(_u32(c.day));
    if (votes.isNotEmpty) {
      w
        ..add(c.hashOfRound(top))
        ..addByte(c.jurySize)
        ..addByte(votes.length);
      for (final v in votes) {
        w
          ..addByte(v.bytes.length >> 8)
          ..addByte(v.bytes.length & 0xFF)
          ..add(v.bytes);
      }
    }
    return parse(w.toBytes());
  }

  /// Reads [body] structurally (no ring signatures); `null` for anything
  /// that is not a canonical closure of form 1 or form 2.
  static Closure? parse(Uint8List body) {
    if (body.length < _kLength) return null;
    final plain = body[0] == kFormPlain;
    if (plain && body.length != _kLength) return null;
    if (!plain && body[0] != kFormProven) return null;
    final copy = Uint8List.fromList(body);
    final language = String.fromCharCodes(copy, 65, 67);
    if (!_isLanguage(language)) return null;
    final category = copy[67];
    if (consequenceOfCategory(category) == null) return null;
    final caseId = Uint8List.sublistView(copy, 1, 33);
    final day = ByteData.sublistView(copy, 68, 72).getUint32(0);
    if (plain) {
      return Closure._(copy, caseId, Uint8List.sublistView(copy, 33, 65),
          language, category, day, null, 0, const []);
    }
    if (copy.length < _kProvenHeader) return null;
    final jurySize = copy[_kLength + 32];
    if (jurySize < JuryVote.kMinRing || jurySize > JuryVote.kMaxRing) {
      return null;
    }
    final count = copy[_kLength + 33];
    if (count != proofCountOf(jurySize)) return null;
    final votes = <JuryVote>[];
    var o = _kProvenHeader;
    for (var i = 0; i < count; i++) {
      if (o + 2 > copy.length) return null;
      final len = (copy[o] << 8) | copy[o + 1];
      o += 2;
      if (o + len > copy.length) return null;
      final v = JuryVote.parse(Uint8List.sublistView(copy, o, o + len));
      o += len;
      if (v == null || v.choice != VoteChoice.reject) return null;
      if (!_sameBytes(v.caseId, caseId)) return null;
      if (votes.isNotEmpty &&
          compareBytes(votes.last.keyImage, v.keyImage) >= 0) {
        return null;
      }
      votes.add(v);
    }
    if (o != copy.length) return null;
    return Closure._(
        copy,
        caseId,
        Uint8List.sublistView(copy, 33, 65),
        language,
        category,
        day,
        Uint8List.sublistView(copy, _kLength, _kLength + 32),
        jurySize,
        List.unmodifiable(votes));
  }

  /// Whether the closure belongs to [held]: same procedure, the copies
  /// equal the case.
  bool matches(HeldCase held) =>
      _sameBytes(caseId, held.ref.caseId) &&
      _sameBytes(channelId, held.file.channelId) &&
      language == held.file.language &&
      category == held.file.category &&
      day == held.file.day;

  /// The full check against the case. Form 1: it belongs to the case
  /// ([matches]). Form 2 as a verdict ([Verdict.verify]): the copies and the
  /// jury size equal the case, the case hash is the case after
  /// [highestRound], and every carried NO verifies against the draw of its
  /// round (§16.4 "Canonical form" as amended, S-14: "it counts before the
  /// deadline only if these votes verify against the rings of their
  /// rounds").
  ///
  /// The same declared limit as [Verdict.verify]: whether a carried NO fell
  /// inside its juror timeout, and whether its juror had been replaced
  /// before (§16.4 "Denominator stays nominal"), needs the votes' ages,
  /// which a device without the votes does not have; the seat ledger
  /// applies both when it assembles ([SeatState.finalRejections]).
  VerdictCheck verify(HeldCase held) {
    if (!matches(held)) {
      return _sameBytes(caseId, held.ref.caseId)
          ? VerdictCheck.caseMismatch
          : VerdictCheck.otherCase;
    }
    if (!proven) return VerdictCheck.valid;
    final c = held.file;
    final ref = held.ref;
    if (jurySize != c.jurySize ||
        ref.jurySize != c.jurySize ||
        ref.rounds.length != c.rounds.length ||
        highestRound >= c.rounds.length ||
        !_sameBytes(caseHash!, c.hashOfRound(highestRound))) {
      return VerdictCheck.caseMismatch;
    }
    for (final v in votes) {
      final round = ref.round(v.juryRound);
      if (round == null || !_distinct(round.ring)) return VerdictCheck.badVote;
      if (v.verify(ref) != VoteCheck.valid) return VerdictCheck.badVote;
    }
    return VerdictCheck.valid;
  }
}

/// Whether a closure with age [closureAgeMinute] counts (§16.4
/// "Precedence"; deadline live 30 days, beta 1 hour, B7 [JuryPeriods]):
/// placed no earlier than the procedural deadline of the case with age
/// [caseStartMinute] — or, at any age, a closure of form 2 whose proof
/// verified against the case ([proofVerified], [Closure.verify] or
/// [checkClosureWithCase]; collection S444 30a "F-2 b").
bool closureEffective({
  required int closureAgeMinute,
  required int caseStartMinute,
  JuryPeriods? periods,
  bool proofVerified = false,
}) =>
    proofVerified ||
    closureAgeMinute >=
        caseStartMinute +
            (periods ?? JuryPeriods.active).procedureDeadlineMinutes;

/// The check of kind "closure": language of the channel; with the case
/// held, the closure must match it (its content is a function of the case)
/// and a proof it carries must verify ([Closure.verify]). Without the case,
/// or with a case that does not record a round a carried vote names,
/// structurally only — as [verdictCheck].
ModerationCheck closureCheck({HeldCase? Function(Uint8List caseId)? caseLookup}) {
  return (Uint8List body) {
    final c = Closure.parse(body);
    if (c == null) return const ModerationCheckResult.refused('malformed closure');
    final held = caseLookup?.call(c.caseId);
    if (held != null) {
      if (!c.matches(held)) {
        return const ModerationCheckResult.refused('closure: caseMismatch');
      }
      if (c.proven && c.highestRound < held.file.rounds.length) {
        final r = c.verify(held);
        if (r != VerdictCheck.valid) {
          return ModerationCheckResult.refused('closure: ${r.name}');
        }
      }
    }
    return ModerationCheckResult.valid(languages: [c.language]);
  };
}

/// The check of a closure by a device that does not hold its case (§16.4
/// "Pull instead of push", owner S444 E-14 F-33 a; S-14 "it is checked as a
/// verdict is"), as [checkVerdictWithCase]. A closure of form 1 carries no
/// proof and names nothing to fetch: it is valid structurally, its age
/// decides ([closureEffective]). A closure of form 2 is checked whole
/// against [fetchedCase]; until that case is at hand it is
/// [VerdictWithCase.caseMissing] and counts only from the deadline on.
VerdictWithCaseResult checkClosureWithCase({
  required Uint8List closureBody,
  required Uint8List? fetchedCase,
  required CaseReading reading,
  SelectionPeriods? periods,
}) {
  final c = Closure.parse(closureBody);
  if (c == null) return const VerdictWithCaseResult.invalid('malformed closure');
  if (!c.proven) return VerdictWithCaseResult.valid;
  return _checkWithFetchedCase(
      what: 'closure',
      caseId: c.caseId,
      highestRound: c.highestRound,
      caseHash: c.caseHash!,
      fetchedCase: fetchedCase,
      reading: reading,
      periods: periods,
      verify: c.verify);
}

// ── Precedence ────────────────────────────────────────────────────────────

enum CaseResultKind {
  /// Neither a valid verdict nor an effective closure: the procedure runs.
  open,

  /// An action verdict — it takes the place of any closure.
  action,

  /// Closed without result.
  noResult,
}

class CaseResult {
  final CaseResultKind kind;
  final Verdict? verdict;
  final Closure? closure;
  const CaseResult._(this.kind, this.verdict, this.closure);

  /// Closed either way: the carried reports are spent (owner S442 E-26
  /// Q-10 a), the procedure's retention runs from its end.
  bool get closed => kind != CaseResultKind.open;
}

/// The result of the procedure [caseId] (§16.4 "Precedence": "an action
/// verdict takes the place of a closure object of the same case, never the
/// reverse"). [verdicts] must be verified ([Verdict.verify]); closures count
/// only when effective ([closureEffective] against [caseStartMinute]). A
/// closure of form 2 counts before the deadline only when [held] is given
/// and its proof verifies against it ([Closure.verify]); without [held] it
/// counts like form 1, from the deadline on.
CaseResult caseResult({
  required Uint8List caseId,
  required Iterable<Verdict> verdicts,
  required Iterable<({Closure closure, int ageMinute})> closures,
  required int caseStartMinute,
  JuryPeriods? periods,
  HeldCase? held,
}) {
  Verdict? best;
  for (final v in verdicts) {
    if (!_sameBytes(v.caseId, caseId)) continue;
    if (best == null || verdictPrecedes(v, best)) best = v;
  }
  if (best != null) return CaseResult._(CaseResultKind.action, best, null);
  Closure? closure;
  for (final c in closures) {
    if (!_sameBytes(c.closure.caseId, caseId)) continue;
    if (!closureEffective(
        closureAgeMinute: c.ageMinute,
        caseStartMinute: caseStartMinute,
        periods: periods,
        proofVerified: c.closure.proven &&
            held != null &&
            c.closure.verify(held) == VerdictCheck.valid)) {
      continue;
    }
    if (closure == null || compareBytes(c.closure.hash, closure.hash) < 0) {
      closure = c.closure;
    }
  }
  if (closure != null) return CaseResult._(CaseResultKind.noResult, null, closure);
  return const CaseResult._(CaseResultKind.open, null, null);
}

// ── Helpers ───────────────────────────────────────────────────────────────

bool _isLanguage(String l) => RegExp(r'^[a-z]{2}$').hasMatch(l);

bool _distinct(List<Uint8List> ring) =>
    {for (final pk in ring) bytesToHex(pk)}.length == ring.length;

Uint8List _u32(int v) {
  final b = ByteData(4)..setUint32(0, v, Endian.big);
  return b.buffer.asUint8List();
}

bool _sameBytes(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
