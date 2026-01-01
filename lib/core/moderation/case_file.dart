/// The case: the object of the moderation channel that a report tally
/// turns into once it reaches the threshold (v4_2 §16.4 "The case", "Jury
/// selection", "Verifiability of the selection", "Voting and replacement";
/// §16.0 kind "case"). Moderation block B5, S443.
///
/// This file is the FORMAT. Assembly, replacement rounds and the check are
/// in `case_assembly.dart`; the case head in `case_head.dart`.
///
/// ── WHAT A CASE CONTAINS (§16.4) ──────────────────────────────────────────
///
/// "channel metadata, category, the evidence-post references, the carried
/// reports with their attestations, and the selection context". The case
/// carries no signature of its own: whoever holds the reports may assemble
/// it (§16.5 "a case is a function of public reports that anyone holding
/// them may assemble"), and two independent placements from the same
/// attestations must be bit-identical so the class keeps one object. Its
/// proof is its content — the reporters' signed reports with their
/// attestations, and the inclusion proofs of the drawn jurors.
///
/// ── THE FORMAT (version 1) ────────────────────────────────────────────────
///
/// ```
/// version (1) = 1
/// channelId (32)               SHA-256(CreatorPubKey), §16.3
/// category (1)                 ReportCategory index, never CSAM (§16.6)
/// language (2)                 ISO 639-1 of the channel, lower case
/// day (4, BE)                  selection period in which the age of the
///                              LATEST carried report begins (Q-9 b)
/// jurySize (1)                 nominal, 5..11, taken from here by everyone
/// channelEntry: len (4) | bytes      the channel's directory entry as held
///                                    (block B3; opaque here)
/// reports: count (2) | per report:   the `threshold` OLDEST valid reports,
///   len (4) | report object (moderation frame, as held and hashed)
///   attestations: count (1) | per attestation: len (2) | bytes
///                                    (block B11; ascending bytewise)
///                              ordered by the minute their age counts from,
///                              then by SHA-256 of the report object
/// evidence: count (2) | 32 each      3..10 evidence-post references: of the
///                                    posts the carried reports name, the
///                                    10 named by the most carried reports,
///                                    at an equal count the smaller SHA-256
///                                    first (owner S444 E-12 F-25 a);
///                                    stored sorted, unique
/// root (32) | candidateCount (4)     Merkle root of the candidates of
///                                    language and day (`merkle.dart`)
/// excluded: count (2) | 32 each      record IDs excluded by no-repeat,
///                                    sorted, unique
/// earlier: count (2) | 32 each       round-0 hashes of the earlier cases of
///                                    the channel the exclusion comes from
/// rounds: count (2, ≥ 1) | per round:
///   juryRound (2, BE) = its index
///   basis: len (4) | bytes           round 0: empty; from round 1 on what
///                                    the case records about the votes and
///                                    timeouts that freed the seats (B7)
///   drawn: count (1) | per juror, nearest to H of the round first:
///     len (2) | registration (`registration.dart`, whole)
///     leafIndex (4) | proof: count (1) | 32 each   (RFC 6962 audit path)
/// ```
///
/// One case has exactly one byte string: every list is in a fixed order and
/// [CaseFile.parse] refuses any other.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/jury_selection.dart';
import 'package:cleona/core/moderation/merkle.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/registration.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;

/// A report as the case carries it: the object and its attestations.
class CarriedReport {
  final Uint8List object;
  final List<Uint8List> attestations;

  CarriedReport(Uint8List object, Iterable<Uint8List> attestations)
      : object = Uint8List.fromList(object),
        attestations = List<Uint8List>.unmodifiable(
            <Uint8List>[for (final a in attestations) Uint8List.fromList(a)]
              ..sort(compareBytes));

  /// SHA-256 of the report object — its "object hash" in the order of the
  /// carried set and in the spent set (Q-10 a).
  late final Uint8List hash = SodiumFFI().sha256(object);
}

/// One drawn juror with its inclusion proof against the case's root.
class CaseDraw {
  final Registration registration;
  final int leafIndex;
  final List<Uint8List> proof;

  CaseDraw(this.registration, this.leafIndex, this.proof);

  late final Uint8List recordId =
      registrationRecordId(registration.pseudonym);
}

/// One draw: round 0 the jury, from round 1 on a replacement round.
class CaseRound {
  final int juryRound;
  final Uint8List basis;
  final List<CaseDraw> drawn;

  CaseRound(this.juryRound, this.basis, this.drawn);
}

class CaseFile {
  static const int kVersion = 1;

  /// "The jury sees exactly: … the 3–10 evidence posts" (§16.4). A case
  /// carrying a channel report whose carried reports name fewer than
  /// [evidenceAtLeast] posts is not formed (owner S444 E-13: the norm
  /// holds); a case of individual-post reports alone needs one post (E-16
  /// F-37 b, `caseEvidenceAtLeast`); of more than
  /// [evidenceAtMost] it carries the most named (E-12 F-25 a).
  static const int evidenceAtLeast = 3;
  static const int evidenceAtMost = 10;

  /// The body as carried in the frame (the kind's own object).
  final Uint8List bytes;
  final Uint8List channelId;
  final int category;
  final String language;
  final int day;
  final int jurySize;
  final Uint8List channelEntry;
  final List<CarriedReport> reports;
  final List<Uint8List> evidence;
  final Uint8List root;
  final int candidateCount;
  final List<Uint8List> excluded;
  final List<Uint8List> earlier;
  final List<CaseRound> rounds;

  CaseFile._(
      this.bytes,
      this.channelId,
      this.category,
      this.language,
      this.day,
      this.jurySize,
      this.channelEntry,
      this.reports,
      this.evidence,
      this.root,
      this.candidateCount,
      this.excluded,
      this.earlier,
      this.rounds);

  /// The framed object — what is held, named and hashed (§16.0).
  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.caseFile, bytes);

  /// SHA-256 of the framed object: what the case head names (§16.4 "the
  /// SHA-256 of the case"). Changes with every replacement round.
  late final Uint8List hash = SodiumFFI().sha256(object.bytes);

  /// SHA-256 of the framed case as it stood in round 0 — the same through
  /// every replacement round; equal to [hash] in round 0. The case names
  /// earlier cases of the channel by it ([earlier]) and orders two
  /// placements by it ([holdsAgainst]). Which of the two hashes a vote
  /// names as its case (the key-image context of B7, `JuryCaseRef.caseId`)
  /// is an open norm question (report S443-BAU-B5): both stay derivable —
  /// [roundZeroHash] from every round, [hashOfRound] for each round.
  late final Uint8List roundZeroHash = hashOfRound(0);

  /// SHA-256 of the framed case as it stood after [round] (0 ≤ round ≤
  /// [juryRound]): the hash the case head of that round names.
  Uint8List hashOfRound(int round) {
    if (round < 0 || round >= rounds.length) {
      throw RangeError.range(round, 0, rounds.length - 1, 'round');
    }
    if (round == rounds.length - 1) return hash;
    return SodiumFFI().sha256(ModerationObject.frame(ModerationKind.caseFile,
            _withRounds(rounds.sublist(0, round + 1)))
        .bytes);
  }

  /// The latest round.
  int get juryRound => rounds.last.juryRound;

  /// The ring of [round] for the vote (§16.4 "Ring = the jurySize drawn
  /// pseudonym pubkeys per the case object"): the pseudonyms of that round
  /// in the order the case records them (nearest to H of the round first).
  List<Uint8List> ringOf(int round) =>
      [for (final d in rounds[round].drawn) d.registration.pseudonym];

  /// The selection point of [round].
  Uint8List selectionPointOf(int round) => selectionPoint(
      channelId: channelId,
      categoryIndex: category,
      day: day,
      juryRound: round);

  /// Every record ID drawn in any round of this case.
  List<Uint8List> get drawnRecordIds =>
      [for (final r in rounds) for (final d in r.drawn) d.recordId];

  /// The SHA-256 of every carried report (hex) — spent once this case is
  /// closed (owner S442 E-26 "Q-10 a").
  Set<String> get reportHashes =>
      {for (final r in reports) bytesToHex(r.hash)};

  /// Same channel, category and report set: two placements of the same
  /// procedure that may differ in the attestations they carry (§16.4).
  bool sameProcedureAs(CaseFile other) =>
      bytesToHex(channelId) == bytesToHex(other.channelId) &&
      category == other.category &&
      reportHashes.length == other.reportHashes.length &&
      reportHashes.containsAll(other.reportHashes);

  /// §16.4: of two cases of the same channel, category and report set "the
  /// one whose `day` is earlier holds, at an equal `day` the one with the
  /// smaller object hash; the other is not drawn for".
  bool holdsAgainst(CaseFile other) {
    if (!sameProcedureAs(other)) {
      throw ArgumentError('not the same channel, category and report set');
    }
    if (day != other.day) return day < other.day;
    return compareBytes(roundZeroHash, other.roundZeroHash) <= 0;
  }

  /// The case with [newRounds] in place of its rounds.
  CaseFile withRounds(List<CaseRound> newRounds) =>
      CaseFile.parse(_withRounds(newRounds))!;

  Uint8List _withRounds(List<CaseRound> newRounds) => encodeCase(
        channelId: channelId,
        category: category,
        language: language,
        day: day,
        jurySize: jurySize,
        channelEntry: channelEntry,
        reports: reports,
        evidence: evidence,
        root: root,
        candidateCount: candidateCount,
        excluded: excluded,
        earlier: earlier,
        rounds: newRounds,
      );

  /// Reads [body] structurally (no cryptography, no report semantics).
  /// `null` for anything that is not the one canonical encoding.
  static CaseFile? parse(Uint8List body) {
    try {
      return _parse(_Reader(body));
    } on RangeError {
      return null;
    } on FormatException {
      return null;
    }
  }

  static CaseFile? _parse(_Reader r) {
    if (r.u8() != kVersion) return null;
    final channelId = r.bytes(32);
    final category = r.u8();
    final language = String.fromCharCodes(r.bytes(2));
    if (!RegExp(r'^[a-z]{2}$').hasMatch(language)) return null;
    final day = r.u32();
    final jurySize = r.u8();
    final channelEntry = r.bytes(r.u32());
    final reports = <CarriedReport>[];
    for (var i = r.u16(); i > 0; i--) {
      final object = r.bytes(r.u32());
      final atts = <Uint8List>[];
      for (var j = r.u8(); j > 0; j--) {
        atts.add(r.bytes(r.u16()));
      }
      if (!_strictlyAscending(atts)) return null;
      reports.add(CarriedReport(object, atts));
    }
    final evidence = r.hashes();
    final root = r.bytes(32);
    final candidateCount = r.u32();
    final excluded = r.hashes();
    final earlier = r.hashes();
    if (!_strictlyAscending(evidence) ||
        !_strictlyAscending(excluded) ||
        !_strictlyAscending(earlier)) {
      return null;
    }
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
        final proof = <Uint8List>[];
        for (var k = r.u8(); k > 0; k--) {
          proof.add(r.bytes(32));
        }
        drawn.add(CaseDraw(reg, leafIndex, proof));
      }
      rounds.add(CaseRound(i, basis, drawn));
    }
    if (!r.done) return null;
    return CaseFile._(
        Uint8List.fromList(r.data),
        channelId,
        category,
        language,
        day,
        jurySize,
        channelEntry,
        List.unmodifiable(reports),
        List.unmodifiable(evidence),
        root,
        candidateCount,
        List.unmodifiable(excluded),
        List.unmodifiable(earlier),
        List.unmodifiable(rounds));
  }

  static bool _strictlyAscending(List<Uint8List> xs) {
    for (var i = 1; i < xs.length; i++) {
      if (compareBytes(xs[i - 1], xs[i]) >= 0) return false;
    }
    return true;
  }
}

/// Encodes a case from its fields (the order of every list is the
/// caller's: `case_assembly.dart` hands them in canonical order, and
/// [CaseFile.parse] refuses any other).
Uint8List encodeCase({
  required Uint8List channelId,
  required int category,
  required String language,
  required int day,
  required int jurySize,
  required Uint8List channelEntry,
  required List<CarriedReport> reports,
  required List<Uint8List> evidence,
  required Uint8List root,
  required int candidateCount,
  required List<Uint8List> excluded,
  required List<Uint8List> earlier,
  required List<CaseRound> rounds,
}) {
  final w = _Writer()
    ..u8(CaseFile.kVersion)
    ..fixed(channelId, 32)
    ..u8(category)
    ..raw(Uint8List.fromList(language.codeUnits))
    ..u32(day)
    ..u8(jurySize)
    ..u32(channelEntry.length)
    ..raw(channelEntry)
    ..u16(reports.length);
  for (final rep in reports) {
    w
      ..u32(rep.object.length)
      ..raw(rep.object)
      ..u8(rep.attestations.length);
    for (final a in rep.attestations) {
      w
        ..u16(a.length)
        ..raw(a);
    }
  }
  w
    ..hashes(evidence)
    ..fixed(root, 32)
    ..u32(candidateCount)
    ..hashes(excluded)
    ..hashes(earlier)
    ..u16(rounds.length);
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
    final d = ByteData(4)..setUint32(0, v);
    _b.add(d.buffer.asUint8List());
  }

  void raw(Uint8List v) => _b.add(v);

  void fixed(Uint8List v, int length) {
    if (v.length != length) throw ArgumentError('expected $length B');
    _b.add(v);
  }

  void hashes(List<Uint8List> xs) {
    u16(xs.length);
    for (final x in xs) {
      fixed(x, 32);
    }
  }

  Uint8List done() => _b.toBytes();
}

class _Reader {
  final Uint8List data;
  int _o = 0;

  _Reader(this.data);

  bool get done => _o == data.length;

  void _need(int n) {
    if (_o + n > data.length) throw RangeError('case truncated');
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

  List<Uint8List> hashes() => [for (var i = u16(); i > 0; i--) bytes(32)];
}
