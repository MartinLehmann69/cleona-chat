/// The case head (owner S442 E-18 "O-19 a"; v4_2 §16.4 "The case head",
/// "Pull instead of push"; §16.0 "Holders"). Moderation block B5, S443.
///
/// §16.4: "With every case, and with every replacement round of it, whoever
/// deposits the case also deposits its case head: a small object of the
/// moderation channel carrying channel, category, language, `day`,
/// `juryRound`, `jurySize` and the SHA-256 of the case. Like the case it is
/// a deterministic function of the report set and its attestations … It is
/// all a phone needs to compute H; a phone holds the case heads of its
/// languages and fetches the full case only when H draws its own
/// pseudonym, then checks that the case hashes to what the head names."
///
/// ── THE FORMAT (version 1, 75 B) ──────────────────────────────────────────
///
/// ```
/// version (1) = 1 | channelId (32) | category (1) | language (2) |
/// day (4, BE) | juryRound (2, BE) | jurySize (1) | caseHash (32)
/// ```
///
/// No signature: anyone holding the case derives the same head ([CaseHead.of]),
/// so a signature would make two placements differ. The field widths are
/// those of the case (`case_file.dart`). `caseHash` is the SHA-256 of the
/// framed case ([CaseFile.hash]), so it changes with every replacement round
/// and each round has a head of its own.
library;

import 'dart:typed_data';

import 'package:cleona/core/moderation/case_file.dart';
import 'package:cleona/core/moderation/jury_selection.dart';
import 'package:cleona/core/moderation/merkle.dart';
import 'package:cleona/core/moderation/moderation_config.dart';
import 'package:cleona/core/moderation/moderation_object.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheck, ModerationCheckResult;

class CaseHead {
  static const int kVersion = 1;
  static const int kLength = 1 + 32 + 1 + 2 + 4 + 2 + 1 + 32;

  final Uint8List bytes;
  final Uint8List channelId;
  final int category;
  final String language;
  final int day;
  final int juryRound;
  final int jurySize;
  final Uint8List caseHash;

  CaseHead._(this.bytes, this.channelId, this.category, this.language,
      this.day, this.juryRound, this.jurySize, this.caseHash);

  /// The head of [c] in its latest round.
  factory CaseHead.of(CaseFile c) {
    final b = BytesBuilder(copy: false)
      ..addByte(kVersion)
      ..add(c.channelId)
      ..addByte(c.category)
      ..add(c.language.codeUnits)
      ..add((ByteData(4)..setUint32(0, c.day)).buffer.asUint8List())
      ..add((ByteData(2)..setUint16(0, c.juryRound)).buffer.asUint8List())
      ..addByte(c.jurySize)
      ..add(c.hash);
    return parse(b.toBytes())!;
  }

  /// Reads [bytes] structurally; `null` for anything else than the one
  /// canonical encoding.
  static CaseHead? parse(Uint8List bytes) {
    if (bytes.length != kLength || bytes[0] != kVersion) return null;
    final copy = Uint8List.fromList(bytes);
    final language = String.fromCharCodes(copy, 34, 36);
    if (!RegExp(r'^[a-z]{2}$').hasMatch(language)) return null;
    final d = ByteData.sublistView(copy);
    return CaseHead._(
      copy,
      Uint8List.sublistView(copy, 1, 33),
      copy[33],
      language,
      d.getUint32(36),
      d.getUint16(40),
      copy[42],
      Uint8List.sublistView(copy, 43, 75),
    );
  }

  /// The framed object (kind [ModerationKind.caseHead]).
  ModerationObject get object =>
      ModerationObject.frame(ModerationKind.caseHead, bytes);

  /// The selection point of the head's round.
  Uint8List get selectionPoint => selectionPointOf(juryRound);

  Uint8List selectionPointOf(int round) => _pointOf(
      channelId: channelId, categoryIndex: category, day: day, round: round);

  /// True if [c] is the case this head names: every field and the hash.
  bool names(CaseFile c) =>
      compareBytes(caseHash, c.hash) == 0 &&
      compareBytes(channelId, c.channelId) == 0 &&
      category == c.category &&
      language == c.language &&
      day == c.day &&
      juryRound == c.juryRound &&
      jurySize == c.jurySize;

  /// The phone's question of §16.4 "Pull instead of push": could the
  /// pseudonym with [ownRecordId] be drawn in this round? Answered from the
  /// registrations of the language the phone holds ([heldCandidates], the
  /// candidate set of [language] and [day]): it is among the
  /// `2 × jurySize` nearest to H of the round — the tolerance band, since
  /// the phone knows neither the case's no-repeat exclusions nor every
  /// registration. Only then the phone fetches the case and reads the
  /// drawn jurors from it (`CaseFile.rounds`).
  bool worthFetching(
          {required Uint8List ownRecordId,
          required Iterable<Uint8List> heldCandidates}) =>
      withinTolerance(
          recordId: ownRecordId,
          point: selectionPoint,
          ownCandidates: heldCandidates,
          jurySize: jurySize);
}

/// H of §16.4 (the head's getter [CaseHead.selectionPoint] shadows the
/// function of `jury_selection.dart` inside the class).
Uint8List _pointOf(
        {required Uint8List channelId,
        required int categoryIndex,
        required int day,
        required int round}) =>
    selectionPoint(
        channelId: channelId,
        categoryIndex: categoryIndex,
        day: day,
        juryRound: round);

/// The check of the kind "case head" for the moderation store
/// (`ModerationStore.setCheck(ModerationKind.caseHead, …)`): the canonical
/// encoding, a case category (never CSAM) and a plausible `jurySize`. A head
/// is language-bound, so the check names its language (the phone holds the
/// heads of its languages, owner S442 E-18 O-19 a). Whether the head names
/// a real case only the case can tell ([CaseHead.names]).
ModerationCheck caseHeadCheck() => (Uint8List body) {
      final h = CaseHead.parse(body);
      if (h == null) return const ModerationCheckResult.refused('malformed');
      if (h.category >= ReportCategory.values.length ||
          h.category == ReportCategory.illegalCSAM.index) {
        return const ModerationCheckResult.refused('no case category');
      }
      if (!CaseRules.plausibleJurySize(h.jurySize)) {
        return const ModerationCheckResult.refused('implausible jurySize');
      }
      return ModerationCheckResult.valid(languages: [h.language]);
    };
