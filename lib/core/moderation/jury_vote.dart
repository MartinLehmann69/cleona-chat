/// The juror's vote of the moderation channel (v4_2 §16.4 "Vote via Linkable
/// Ring Signature", "Voting and replacement", "Verdict"; §16.5 "Pseudonyms",
/// "Key validity"; §16.0 kind "vote" of channel 3). Moderation block B7,
/// S443.
///
/// This file is a checked library only: object, encoding, signature, check.
/// It sends nothing, starts no timer and reads no clock (CLAUDE.md rule 5).
/// Seat and deadline logic: `seat_ledger.dart`.
///
/// ── WHAT THE NORM FIXES ────────────────────────────────────────────────────
///
/// ```
/// vote     = (fallId, stimme, LRS-Signatur)   (§16.4, verbatim) german-ok
/// Ring     = the jurySize drawn pseudonym pubkeys per the case object
/// Key-Image deterministic from (sk_pseudonym, fallId)
/// ```
///
///   * the vote value is in the object, open (§16.4 "Ballot secrecy": "The
///     vote is in the object"; owner S442 E-25 Q-5 b);
///   * the ring signature is made over the verdict core hash
///     `SHA-256(juryId ‖ channelId ‖ reportId ‖ vote ‖ consequence ‖ day ‖
///     juryRound)` (§16.4 "Verdict cryptography") — so the value a juror
///     signed cannot be re-read as another one;
///   * the key image is deterministic per (key, case): two votes of one juror
///     in one case carry the same key image and count once — the one with
///     the smaller hash (owner S444 E-13, F-32 (1) b) —; across cases it
///     is unlinkable (§16.4 "Double vote");
///   * the ring of a replacement round is the draw of that round, never
///     fewer than 5 members (§16.4 "Replacement rounds"), so the ring size
///     is 5..11 (`jurySize` 5..11, §16.4 table "Jury size").
///
/// ── THE FORMAT (version 1, the body inside the frame of kind 6) ──────────
///
/// ```
/// version (1) = 1 | caseId (32) | juryRound (2, BE) | choice (1) |
/// ring size (1, 5..11) | key image (32) | signature (ring size × 64)
///
/// choice: 0 approve, 1 reject, 2 abstain (the indices of `JuryVote` in
///         moderation_config.dart, which the old verdict path signed)
/// ```
///
/// 773 B at a ring of 11, 389 B at 5 (69 B header + 64 B per member) — it rides whole in a cover packet
/// (§16.5 "Feed-in" (1)). The ring itself is not carried: it is the draw
/// the case records for that round, and the check takes it from the case
/// ([JuryCaseRef]). The encoding is canonical in the sense that one byte
/// string parses to exactly one vote and re-encodes to the same bytes; two
/// casts of the same vote are NOT bit-identical (the ring signature is
/// randomized) — they deduplicate over the key image, not over the hash.
///
/// ── THE KEY-IMAGE CONTEXT ──────────────────────────────────────────────────
///
/// `context = "cleona-jury-vote-v1" ‖ caseId`. The label separates the
/// moderation votes from the polls of §18.4, which use the same primitive
/// with their poll id as context; without it a poll whose id equals a case
/// id would link a juror's vote to a poll answer. The label is a fixed
/// identifier in a signature (CLAUDE.md rule 12, exception) — changing it
/// orphans every vote in the network.
library;

import 'dart:typed_data';

import 'package:cleona/core/crypto/linkable_ring_signature.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/moderation_store.dart'
    show ModerationCheckResult;

/// The three options (§16.4 "Voting and replacement": "Options are Approve /
/// Reject / Abstain; only approvals count toward the quorum").
enum VoteChoice {
  approve,
  reject,
  abstain;

  /// The wire byte: the index, as `JuryVote` (moderation_config.dart) maps it.
  int get wire => index;

  static VoteChoice? fromWire(int b) =>
      b >= 0 && b < VoteChoice.values.length ? VoteChoice.values[b] : null;
}

/// One round of the case: who was drawn, and from which minute its juror
/// timeout counts (§16.4 "Every period of this procedure counts from the
/// age (§16.0) of the object that starts it: the juror timeout … from the
/// case (for a replacement round, from its case head)").
class JuryRoundRef {
  /// 0 for the first draw, `+ 1` per replacement round (§16.4).
  final int juryRound;

  /// The drawn role pseudonyms (Ed25519, 32 B each) in the order the case
  /// records them. Signer and checker must use the same order; this file
  /// does not sort.
  final List<Uint8List> ring;

  /// Age of the object that starts this round, in minutes since
  /// 1970-01-01 00:00 UTC: the case for round 0, the case head of the round
  /// otherwise (§16.0 "The attestation": whole UTC days in the live network
  /// — pass `day × 1440` there —, minutes in the beta network).
  final int startMinute;

  JuryRoundRef({
    required this.juryRound,
    required List<Uint8List> ring,
    required this.startMinute,
  }) : ring = List.unmodifiable(ring) {
    if (juryRound < 0 || juryRound > 0xFFFF) {
      throw ArgumentError.value(juryRound, 'juryRound', 'out of range');
    }
    if (ring.length < JuryVote.kMinRing || ring.length > JuryVote.kMaxRing) {
      throw ArgumentError('ring of ${ring.length}: must be '
          '${JuryVote.kMinRing}..${JuryVote.kMaxRing} (§16.4)');
    }
    for (final pk in ring) {
      if (pk.length != 32) throw ArgumentError('ring member not 32 B');
    }
  }
}

/// What the vote and the seat ledger need from a case (block B5,
/// `case_*.dart`), and nothing more. B5 builds it from the case object and
/// its case heads; this file imports nothing of B5.
class JuryCaseRef {
  /// The identifier of the procedure the vote names (§16.4 "a vote names
  /// the case it was cast in"), 32 B. It is the key-image context, so it
  /// must stay the same over all rounds of one procedure — otherwise a
  /// juror drawn in two rounds would carry two key images (see the report
  /// S443-BAU-B7, question 1).
  final Uint8List caseId;

  /// `channelId = Hash(CreatorPubKey)` (§16.3), 32 B.
  final Uint8List channelId;

  /// The `reportId` of the verdict core hash (§16.4 "Verdict
  /// cryptography"), 32 B — defined by B5 (report S443-BAU-B7, question 2).
  final Uint8List reportId;

  /// The consequence of the case's category (§16.4 table of categories);
  /// the index of `JuryConsequence` as the old core hash signed it.
  final int consequence;

  /// The selection period `day` (§16.4 "Jury selection").
  final int day;

  /// The nominal jury size, taken from the case object, 5..11 (§16.4 "The
  /// value is taken from the case object, not recomputed locally").
  final int jurySize;

  /// Age of the case in minutes (start of the procedural deadline, §16.4).
  final int caseStartMinute;

  /// The rounds in ascending order, round 0 first, without gaps.
  final List<JuryRoundRef> rounds;

  JuryCaseRef({
    required this.caseId,
    required this.channelId,
    required this.reportId,
    required this.consequence,
    required this.day,
    required this.jurySize,
    required this.caseStartMinute,
    required List<JuryRoundRef> rounds,
  }) : rounds = List.unmodifiable(rounds) {
    if (caseId.length != 32 || channelId.length != 32 || reportId.length != 32) {
      throw ArgumentError('caseId, channelId and reportId must be 32 B');
    }
    if (jurySize < JuryVote.kMinRing || jurySize > JuryVote.kMaxRing) {
      throw ArgumentError.value(jurySize, 'jurySize', 'must be 5..11 (§16.4)');
    }
    if (day < 0 || day > 0xFFFFFFFF || consequence < 0 || consequence > 0xFF) {
      throw ArgumentError('day or consequence out of range');
    }
    if (rounds.isEmpty) throw ArgumentError('a case has round 0');
    for (var i = 0; i < rounds.length; i++) {
      if (rounds[i].juryRound != i) {
        throw ArgumentError('rounds must be 0, 1, 2, … without gaps');
      }
    }
    if (rounds.first.ring.length != jurySize) {
      throw ArgumentError('the ring of round 0 is the nominal jury');
    }
  }

  /// Quorum: 2/3 of the NOMINAL jury size, rounded up (§16.4 table
  /// "Quorum": "5 jurors → 4 approvals").
  int get quorum => (2 * jurySize + 2) ~/ 3;

  JuryRoundRef? round(int juryRound) =>
      juryRound >= 0 && juryRound < rounds.length ? rounds[juryRound] : null;
}

/// Why a vote is not counted.
enum VoteCheck {
  valid,

  /// Not a canonical version-1 encoding.
  malformed,

  /// The vote names another case.
  otherCase,

  /// The case records no such round.
  unknownRound,

  /// The ring size in the vote is not the size of the round's draw.
  ringMismatch,

  /// The ring signature does not verify against the round's draw — also
  /// when a drawn pseudonym is no valid point (`LinkableRingSignature.verify`
  /// rejects the whole ring then, §16.5 "Key validity").
  badSignature,
}

class JuryVote {
  static const int kVersion = 1;
  static const String kContextLabel = 'cleona-jury-vote-v1';

  /// Ring bounds: `jurySize` 5..11 (§16.4 "Jury size"), and a replacement
  /// ring never below 5 (§16.4 "Replacement rounds").
  static const int kMinRing = 5;
  static const int kMaxRing = 11;

  static const int _kHeader = 1 + 32 + 2 + 1 + 1 + 32;
  static const int _kSlot = 64;

  /// The exact bytes as carried (the body of the frame).
  final Uint8List bytes;
  final Uint8List caseId;
  final int juryRound;
  final VoteChoice choice;
  final int ringSize;
  final Uint8List keyImage;
  final Uint8List signature;

  JuryVote._(this.bytes, this.caseId, this.juryRound, this.choice,
      this.ringSize, this.keyImage, this.signature);

  /// The key-image context of a case.
  static Uint8List contextOf(Uint8List caseId) {
    final label = kContextLabel.codeUnits;
    return Uint8List(label.length + caseId.length)
      ..setRange(0, label.length, label)
      ..setRange(label.length, label.length + caseId.length, caseId);
  }

  /// The key image a juror's vote in [caseId] will carry — to know before
  /// casting whether its own vote is already held (§16.4 "Double vote").
  static Uint8List keyImageFor({
    required Uint8List signerSk,
    required Uint8List signerPk,
    required Uint8List caseId,
  }) =>
      LinkableRingSignature.deriveKeyImage(
          signerSk: signerSk, signerPk: signerPk, context: contextOf(caseId));

  /// The verdict core hash (§16.4 "Verdict cryptography"): SHA-256 over
  /// `juryId ‖ channelId ‖ reportId ‖ vote ‖ consequence ‖ day ‖ juryRound`,
  /// `juryId` being the case id, the four numbers 4 B big-endian each — the
  /// layout of `computeVerdictCoreHash` (jury_selection.dart). The verdict
  /// (B8) recomputes it with this function.
  static Uint8List coreHash(JuryCaseRef c, VoteChoice choice, int juryRound) {
    final b = BytesBuilder(copy: false)
      ..add(c.caseId)
      ..add(c.channelId)
      ..add(c.reportId)
      ..add(_u32(choice.wire))
      ..add(_u32(c.consequence))
      ..add(_u32(c.day))
      ..add(_u32(juryRound));
    return SodiumFFI().sha256(b.toBytes());
  }

  /// Casts the vote of the drawn pseudonym ([signerSk] the 64 B libsodium
  /// secret key, [signerPk] its public key) in [juryRound] of [c].
  /// Throws if the round does not exist or the signer is not in its draw.
  factory JuryVote.cast({
    required JuryCaseRef c,
    required int juryRound,
    required VoteChoice choice,
    required Uint8List signerSk,
    required Uint8List signerPk,
  }) {
    final r = c.round(juryRound);
    if (r == null) throw ArgumentError('the case has no round $juryRound');
    final sig = LinkableRingSignature.sign(
      message: coreHash(c, choice, juryRound),
      context: contextOf(c.caseId),
      ringMembers: r.ring,
      signerSk: signerSk,
      signerPk: signerPk,
    );
    final n = r.ring.length;
    final out = Uint8List(_kHeader + n * _kSlot);
    out[0] = kVersion;
    out.setRange(1, 33, c.caseId);
    out[33] = juryRound >> 8;
    out[34] = juryRound & 0xFF;
    out[35] = choice.wire;
    out[36] = n;
    out.setRange(37, 69, sig.keyImage);
    out.setRange(69, out.length, sig.signature);
    return parse(out)!;
  }

  /// Reads [bytes] structurally (no cryptography); `null` for anything that
  /// is not a canonical version-1 vote.
  static JuryVote? parse(Uint8List bytes) {
    if (bytes.length < _kHeader + kMinRing * _kSlot) return null;
    if (bytes[0] != kVersion) return null;
    final choice = VoteChoice.fromWire(bytes[35]);
    if (choice == null) return null;
    final n = bytes[36];
    if (n < kMinRing || n > kMaxRing) return null;
    if (bytes.length != _kHeader + n * _kSlot) return null;
    final copy = Uint8List.fromList(bytes);
    return JuryVote._(
      copy,
      Uint8List.sublistView(copy, 1, 33),
      (copy[33] << 8) | copy[34],
      choice,
      n,
      Uint8List.sublistView(copy, 37, 69),
      Uint8List.sublistView(copy, 69),
    );
  }

  /// SHA-256 over the body. Of two votes with one key image the one with
  /// the smaller hash counts (owner S444 E-13, F-32 (1) b; `seat_ledger.dart`
  /// `_countedAt`, with its price).
  Uint8List get hash => SodiumFFI().sha256(bytes);

  /// The full check against the case: same case, the round exists, the
  /// ring size is the round's draw, the ring signature verifies over the
  /// core hash of the value in the object.
  VoteCheck verify(JuryCaseRef c) {
    if (!_equal(caseId, c.caseId)) return VoteCheck.otherCase;
    final r = c.round(juryRound);
    if (r == null) return VoteCheck.unknownRound;
    if (r.ring.length != ringSize) return VoteCheck.ringMismatch;
    final ok = LinkableRingSignature.verify(
      message: coreHash(c, choice, juryRound),
      context: contextOf(c.caseId),
      keyImage: keyImage,
      ringMembers: r.ring,
      signature: signature,
    );
    return ok ? VoteCheck.valid : VoteCheck.badSignature;
  }

  /// The check of kind "vote" for the holdings (B1, `ModerationStore.setCheck`
  /// in moderation_store.dart). A vote is not language-bound
  /// (`ModerationKind.languageBound`, moderation_object.dart): the result
  /// names no language. [caseLookup] gives the case when this device holds
  /// it; then the vote is checked whole and a wrong signature refused. When
  /// the case — or the round — is not held here the vote is checked
  /// structurally only: refusing it would put it into the rejected set for
  /// good (§16.0 "Rejected identifiers"), although it may be valid. It is
  /// counted only by the seat ledger, which checks it whole.
  static ModerationCheckResult moderationCheck(
    Uint8List body, {
    JuryCaseRef? Function(Uint8List caseId)? caseLookup,
  }) {
    final v = parse(body);
    if (v == null) return const ModerationCheckResult.refused('malformed vote');
    final c = caseLookup?.call(v.caseId);
    if (c == null) return ModerationCheckResult.valid();
    final r = v.verify(c);
    return switch (r) {
      VoteCheck.valid || VoteCheck.unknownRound => ModerationCheckResult.valid(),
      _ => ModerationCheckResult.refused('vote: ${r.name}'),
    };
  }

  static Uint8List _u32(int v) {
    final b = ByteData(4)..setUint32(0, v, Endian.big);
    return b.buffer.asUint8List();
  }

  static bool _equal(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }
}

/// Byte order of key images and hashes: lexicographic, unsigned.
int compareBytes(Uint8List a, Uint8List b) {
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}
