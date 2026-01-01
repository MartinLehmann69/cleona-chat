/// The seats of a jury and the state of a case at one minute (v4_2 §16.4
/// "Voting and replacement", "Numeric parameters", "Every period of this
/// procedure counts from the age", "Beta network", "Canonical form";
/// §16.5 "Key validity"). Moderation block B7, S443.
///
/// ── NO CLOCK ───────────────────────────────────────────────────────────────
///
/// [evaluateSeats] is a pure function of the case ([JuryCaseRef]), the votes
/// held with their ages, and the minute of the event that asks (a vote
/// arrives, a case head arrives, the user opens the requests tab — §16.0
/// "Fetching is an event, never a clock"). It schedules nothing, starts no
/// timer and sends nothing (CLAUDE.md rule 5). Two holders with the same
/// objects and the same attestations get the same state for the same
/// minute.
///
/// ── THE RULES (§16.4 "Voting and replacement") ─────────────────────────────
///
///   * a NO consumes its seat for good; an APPROVAL occupies its seat and
///     counts toward the quorum;
///   * an ABSTENTION frees its seat at once; a TIMEOUT (juror timeout
///     without a vote, counted from the start of the juror's round) frees
///     it later; a vote after the timeout of its round does not count — the
///     seat was free;
///   * a replacement round (`juryRound + 1`) is due only while at least 5
///     seats are open; with fewer and nobody left to vote, the case is
///     closed with the state on hand;
///   * once the quorum can no longer be reached (`jurySize − rejections <
///     quorum`), no replacement round is drawn: the case is closed without
///     result at once, as with exhausted rounds (owner S444 E-13, F-32 (2)
///     b); for this a NO is final ([_finalRejections], the one place —
///     owner S444 E-16 "F-36 a");
///   * one key image counts once; of two votes with one key image the one
///     with the smaller vote hash counts (owner S444 E-13, F-32 (1) b) —
///     except that a key image which counted as an abstention when a later
///     round was drawn was replaced and keeps that abstention (§16.4
///     "Denominator stays nominal": "their key image no longer counts");
///     see [_countedAt] for the price;
///   * the quorum is 2/3 of the NOMINAL jury size, rounded up — whoever was
///     replaced lost the right to vote, the denominator does not dilute;
///   * a round whose draw holds a pseudonym that is no valid Ed25519 point
///     (or a pseudonym twice) can carry no vote at all
///     (`LinkableRingSignature.verify` rejects the whole ring); its seats are
///     open at once (§16.5 "Key validity": "immediately eligible for a
///     replacement round, without waiting out the two days");
///   * no vote counts whose age is at or after the procedural deadline; a
///     case that has not reached the quorum by then closes without result.
///
/// Ages are minutes since 1970-01-01 00:00 UTC (§16.0 "The attestation"):
/// the beta network counts in minutes, the live network in whole UTC days —
/// a live caller passes `day × 1440`, and the live periods below are whole
/// days, so "vote day < start day + 2" holds exactly.
library;

import 'dart:typed_data';

import 'package:cleona/core/config/network_channel.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/moderation/jury_vote.dart';
import 'package:cleona/core/util/hex.dart' show bytesToHex;

/// The two periods of the seat logic, per network.
class JuryPeriods {
  /// "Juror timeout: 2 days without a vote → seat becomes free" (v4_2
  /// §16.4 table, Z. 7358); beta network 10 minutes (§16.4 "Beta network",
  /// Z. 7392; owner S442 E-25 Q-5 b).
  final int jurorTimeoutMinutes;

  /// "Procedural deadline (wall clock): 30 days from case creation,
  /// thereafter closure without a result" (§16.4 table, Z. 7361); beta
  /// network 1 hour (§16.4 "Beta network", Z. 7395).
  final int procedureDeadlineMinutes;

  const JuryPeriods._(this.jurorTimeoutMinutes, this.procedureDeadlineMinutes);

  static const JuryPeriods live = JuryPeriods._(2 * 1440, 30 * 1440);
  static const JuryPeriods beta = JuryPeriods._(10, 60);

  static JuryPeriods forNetwork(NetworkChannel network) =>
      network == NetworkChannel.live ? live : beta;

  /// The periods of the network this build runs on.
  static JuryPeriods get active => forNetwork(activeNetworkChannel);
}

/// A vote as this device holds it: the object and its age (§16.0, the
/// earliest of two attestations under different witness keys).
class HeldVote {
  final JuryVote vote;
  final int ageMinute;
  const HeldVote(this.vote, this.ageMinute);
}

enum CaseOutcome {
  /// Votes may still come; nothing is due.
  running,

  /// At least 5 seats are open: the next round is due, drawing
  /// [SeatState.openSeats] candidates (B5 builds it with its case head).
  replacementDue,

  /// The approvals reach the quorum: the verdict may be assembled (B8)
  /// from [SeatState.verdictVotes].
  approved,

  /// Fewer than 5 seats open and nobody left to vote, quorum not reached —
  /// or the quorum can no longer be reached (`jurySize − rejections <
  /// quorum`, owner S444 E-13, F-32 (2) b; then also with votes pending and
  /// with ≥ 5 open seats, no replacement round is drawn):
  /// closed with the state on hand. The closure object "without result"
  /// may be placed at once when the quorum can no longer be reached
  /// ([SeatState.quorumUnreachable]) — it then carries
  /// [SeatState.closureVotes] as its proof (owner S444 E-13 F-32 (2) b with
  /// collection 30a F-2 b; §16.4 "Canonical form") —, otherwise only from
  /// [SeatState.closurePlaceableAtMinute] on (§16.4 "Precedence").
  exhausted,

  /// The procedural deadline has passed without the quorum: closure without
  /// result, placeable now.
  deadlineExpired,
}

/// The tally of one round.
class RoundTally {
  final int juryRound;
  final int drawn;
  final bool ringValid;
  final int approvals;
  final int rejections;
  final int abstentions;

  /// Seats of this round that may still vote (before its timeout).
  final int pending;

  const RoundTally(this.juryRound, this.drawn, this.ringValid, this.approvals,
      this.rejections, this.abstentions, this.pending);

  /// Seats held for good: approvals and rejections.
  int get bound => approvals + rejections;
}

class SeatState {
  final int atMinute;
  final int jurySize;
  final int quorum;
  final List<RoundTally> rounds;
  final int openSeats;
  final CaseOutcome outcome;

  /// `case age + procedural deadline` — the first minute a closure object
  /// "without result" may be placed (§16.4 "Precedence").
  final int closurePlaceableAtMinute;

  /// The counted votes, one per key image, ascending by key image.
  final List<HeldVote> counted;

  /// Rounds ≥ 1 whose draw does not match the seats that were open when it
  /// started (replacement only at ≥ 5 open seats, exactly as many drawn).
  /// Empty for a case B5 built by these rules.
  final List<int> roundMismatches;

  /// The rejections leave fewer seats than the quorum (owner S444 E-13,
  /// F-32 (2) b). Counted by [_finalRejections], where a NO is final — not
  /// by [rejections], where the smaller hash may have turned it.
  final bool quorumUnreachable;

  /// The NO votes [quorumUnreachable] is counted from ([_finalRejections]):
  /// one per key image — of one key image the NO with the smaller vote hash
  /// —, ascending by key image.
  final List<HeldVote> finalRejections;

  const SeatState._(
      this.atMinute,
      this.jurySize,
      this.quorum,
      this.rounds,
      this.openSeats,
      this.outcome,
      this.closurePlaceableAtMinute,
      this.counted,
      this.roundMismatches,
      this.quorumUnreachable,
      this.finalRejections);

  /// How many NO votes prove that the quorum can no longer be reached: the
  /// smallest number with `jurySize − no < quorum`.
  static int closureProofCountOf(int jurySize, int quorum) =>
      jurySize - quorum + 1;

  /// The votes a closure placed before the deadline carries as its proof
  /// (§16.4 "Canonical form", collection S444 30a F-2 b): exactly
  /// `jurySize − quorum + 1` NO votes of distinct key images — the ones with
  /// the smallest key images —, ascending by key image. Empty unless the
  /// case is [CaseOutcome.exhausted] because [quorumUnreachable].
  List<HeldVote> get closureVotes {
    if (outcome != CaseOutcome.exhausted || !quorumUnreachable) return const [];
    final n = closureProofCountOf(jurySize, quorum);
    if (finalRejections.length < n) return const [];
    return List.unmodifiable(finalRejections.take(n));
  }

  int get approvals => rounds.fold(0, (s, r) => s + r.approvals);
  int get rejections => rounds.fold(0, (s, r) => s + r.rejections);
  int get abstentions => rounds.fold(0, (s, r) => s + r.abstentions);
  int get pendingSeats => rounds.fold(0, (s, r) => s + r.pending);

  /// The votes the verdict carries (§16.4 "Canonical form"): exactly
  /// `quorum` approvals — the ones with the smallest key images —, sorted
  /// ascending by key image. Empty unless [outcome] is approved.
  List<HeldVote> get verdictVotes {
    if (outcome != CaseOutcome.approved) return const [];
    return List.unmodifiable(counted
        .where((h) => h.vote.choice == VoteChoice.approve)
        .take(quorum));
  }
}

/// The state of case [c] at minute [atMinute], from the votes held.
/// A vote that does not verify against the case, names another case or a
/// round the case does not record, is ignored.
SeatState evaluateSeats({
  required JuryCaseRef c,
  required Iterable<HeldVote> votes,
  required int atMinute,
  JuryPeriods? periods,
}) {
  final p = periods ?? JuryPeriods.active;
  final verified = [
    for (final h in votes)
      if (h.vote.verify(c) == VoteCheck.valid) h,
  ];
  final ringValid = [for (final r in c.rounds) _ringValid(r.ring)];
  final state = _evaluate(c, c.rounds.length, verified, ringValid, atMinute, p);

  // Each replacement round must have drawn exactly the seats that were open
  // when it started, and only at ≥ 5 (§16.4 "Replacement rounds").
  final mismatches = <int>[];
  for (var r = 1; r < c.rounds.length; r++) {
    final before = _evaluate(
        c, r, verified, ringValid, c.rounds[r].startMinute, p);
    if (before.outcome != CaseOutcome.replacementDue ||
        before.openSeats != c.rounds[r].ring.length) {
      mismatches.add(r);
    }
  }
  return SeatState._(
      state.atMinute,
      state.jurySize,
      state.quorum,
      state.rounds,
      state.openSeats,
      state.outcome,
      state.closurePlaceableAtMinute,
      state.counted,
      List.unmodifiable(mismatches),
      state.quorumUnreachable,
      state.finalRejections);
}

SeatState _evaluate(JuryCaseRef c, int roundCount, List<HeldVote> verified,
    List<bool> ringValid, int t, JuryPeriods p) {
  final deadline = c.caseStartMinute + p.procedureDeadlineMinutes;

  // A key image that counted as an abstention when a later round was drawn
  // had its seat drawn anew: it was replaced and keeps that abstention
  // (§16.4 "Denominator stays nominal"). Rounds in ascending order, each
  // judged with the votes held at its start and the replacements before it.
  final replaced = <String, HeldVote>{};
  for (var r = 1; r < roundCount; r++) {
    final s = c.rounds[r].startMinute;
    if (s > t) continue;
    _countedAt(c, r, verified, ringValid, s, deadline, p, replaced)
        .forEach((image, h) {
      if (h.vote.choice == VoteChoice.abstain) replaced[image] ??= h;
    });
  }
  final counted = _countedAt(
          c, roundCount, verified, ringValid, t, deadline, p, replaced)
      .values
      .toList()
    ..sort((a, b) => compareBytes(a.vote.keyImage, b.vote.keyImage));

  final tallies = <RoundTally>[];
  var occupied = 0;
  for (var r = 0; r < roundCount; r++) {
    final drawn = c.rounds[r].ring.length;
    if (!ringValid[r]) {
      tallies.add(RoundTally(r, drawn, false, 0, 0, 0, 0));
      continue;
    }
    var a = 0, j = 0, s = 0;
    for (final h in counted) {
      if (h.vote.juryRound != r) continue;
      switch (h.vote.choice) {
        case VoteChoice.approve:
          a++;
        case VoteChoice.reject:
          j++;
        case VoteChoice.abstain:
          s++;
      }
    }
    final unvoted = drawn - a - j - s;
    final before = t < c.rounds[r].startMinute + p.jurorTimeoutMinutes &&
        t < deadline;
    final pending = before && unvoted > 0 ? unvoted : 0;
    final tally = RoundTally(r, drawn, true, a, j, s, pending);
    tallies.add(tally);
    occupied += tally.bound + pending;
  }
  final open = c.jurySize - occupied < 0 ? 0 : c.jurySize - occupied;
  final approvals = tallies.fold(0, (sum, r) => sum + r.approvals);
  final pendingAll = tallies.fold(0, (sum, r) => sum + r.pending);
  final finalNo = _finalRejections(
      c, roundCount, verified, ringValid, t, deadline, p, replaced);
  final unreachable = c.jurySize - finalNo.length < c.quorum;

  final CaseOutcome outcome;
  if (approvals >= c.quorum) {
    outcome = CaseOutcome.approved;
  } else if (t >= deadline) {
    outcome = CaseOutcome.deadlineExpired;
  } else if (unreachable) {
    // Every NO consumes its seat for good; with fewer seats left than the
    // quorum no approval can still decide. No replacement round is drawn —
    // it would only use up the jurors of the language through the
    // no-repeat rule — and the case closes without result at once, as
    // with exhausted rounds (owner S444 E-13, F-32 (2) b).
    outcome = CaseOutcome.exhausted;
  } else if (open >= JuryVote.kMinRing) {
    outcome = CaseOutcome.replacementDue;
  } else if (pendingAll == 0) {
    outcome = CaseOutcome.exhausted;
  } else {
    outcome = CaseOutcome.running;
  }
  return SeatState._(t, c.jurySize, c.quorum, List.unmodifiable(tallies), open,
      outcome, deadline, List.unmodifiable(counted), const [], unreachable,
      List.unmodifiable(finalNo));
}

/// THE ONE PLACE that says how a double vote counts for "the quorum can no
/// longer be reached" (owner S444 E-13, F-32 (2) b; E-16 "F-36 a"): the
/// key images with at least one NO among
/// their eligible votes ([_eligibleAt]), one NO each — of one key image the
/// NO with the smaller vote hash, so two holders with the same votes carry
/// the same proof (§16.4 "Canonical form") —, ascending by key image; their
/// number decides. A NO is final here, even when a
/// vote with a smaller hash of the same key image counts otherwise
/// (§16.4 "A no consumes the seat permanently", "the no blocks"). A key
/// image that was replaced ([replaced]) lost its voting right and counts
/// no NO. Everywhere else F-32 (1) b holds ([_countedAt]).
///
/// Why (owner S444 E-16 "F-36 a"): with F-32 (1) b alone a juror could
/// replace a NO by a YES with a smaller hash, and "unreachable" would never
/// be final.
List<HeldVote> _finalRejections(
    JuryCaseRef c,
    int roundCount,
    List<HeldVote> verified,
    List<bool> ringValid,
    int t,
    int deadline,
    JuryPeriods p,
    Map<String, HeldVote> replaced) {
  final best = <String, HeldVote>{};
  for (final h in _eligibleAt(c, roundCount, verified, ringValid, t, deadline, p)) {
    if (h.vote.choice != VoteChoice.reject) continue;
    final image = bytesToHex(h.vote.keyImage);
    if (replaced.containsKey(image)) continue;
    final prev = best[image];
    if (prev == null || compareBytes(h.vote.hash, prev.vote.hash) < 0) {
      best[image] = h;
    }
  }
  return best.values.toList()
    ..sort((a, b) => compareBytes(a.vote.keyImage, b.vote.keyImage));
}

/// The votes that may count at minute [t], over the first [roundCount]
/// rounds: held by then, of a valid ring, before the timeout of their round
/// and before the procedural [deadline].
Iterable<HeldVote> _eligibleAt(JuryCaseRef c, int roundCount,
    List<HeldVote> verified, List<bool> ringValid, int t, int deadline,
    JuryPeriods p) sync* {
  for (final h in verified) {
    final r = h.vote.juryRound;
    if (r >= roundCount || !ringValid[r]) continue;
    if (h.ageMinute > t) continue;
    final roundEnd = c.rounds[r].startMinute + p.jurorTimeoutMinutes;
    if (h.ageMinute >= roundEnd || h.ageMinute >= deadline) continue;
    yield h;
  }
}

/// The counted vote per key image (hex) at minute [t], over the eligible
/// votes of the first [roundCount] rounds ([_eligibleAt]).
///
/// One key image counts once (§16.4 "Double vote"). Of two votes with one
/// key image the one with the smaller vote hash (SHA-256 of the body) counts
/// — the value and the object both (owner S444 E-13, F-32 (1) b). Two
/// holders with the same votes count the same, whatever the order of
/// arrival or the attestations.
///
/// PRICE of F-32 (1) b (report S443-BAU-B7, question 3): the ring signature
/// is randomized, so a juror can re-cast until the new vote's hash is smaller
/// than his earlier one (two casts on average) and thereby change his value
/// at will while his round is open — a NO into a YES, an ABSTENTION into a
/// YES. As long as no replacement round was drawn this changes no seat
/// count beyond the juror's own seat (an abstention taken back re-binds the
/// seat it had freed, and fewer seats are open).
///
/// What it must not do is occupy a seat twice: after an abstention freed the
/// seat and a replacement round drew a new juror for it, a YES with a smaller
/// hash would count in the old round AND the new juror in the new one. That
/// is closed by [replaced]: a key image that counted as an abstention at the
/// start of a later round keeps that abstention whatever comes after (§16.4
/// "Denominator stays nominal": "Whoever was replaced in a replacement round
/// loses their voting right; their key image no longer counts"). The rule
/// (1) b still decides among the votes held up to that start.
Map<String, HeldVote> _countedAt(
    JuryCaseRef c,
    int roundCount,
    List<HeldVote> verified,
    List<bool> ringValid,
    int t,
    int deadline,
    JuryPeriods p,
    Map<String, HeldVote> replaced) {
  final best = <String, HeldVote>{};
  for (final h in _eligibleAt(c, roundCount, verified, ringValid, t, deadline, p)) {
    final image = bytesToHex(h.vote.keyImage);
    if (replaced.containsKey(image)) continue;
    final prev = best[image];
    if (prev == null || compareBytes(h.vote.hash, prev.vote.hash) < 0) {
      best[image] = h;
    }
  }
  for (final e in replaced.entries) {
    if (ringValid[e.value.vote.juryRound] && e.value.vote.juryRound < roundCount) {
      best[e.key] = e.value;
    }
  }
  return best;
}

/// Every member a valid Ed25519 point of the main subgroup, none twice.
bool _ringValid(List<Uint8List> ring) {
  final sodium = SodiumFFI();
  final seen = <String>{};
  for (final pk in ring) {
    if (!sodium.ed25519IsValidPoint(pk)) return false;
    if (!seen.add(bytesToHex(pk))) return false;
  }
  return true;
}
