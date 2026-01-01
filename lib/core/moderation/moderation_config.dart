/// Central configuration for the decentralized moderation system.
///
/// Contains all timeouts, thresholds, and tuning parameters.
/// [ModerationConfig.production] provides the values of the norm. There is
/// no test or lab preset and no switch to one at run time (§28.11 T-5): the
/// beta network shortens ages and periods for every beta device alike
/// (§16.4 "Beta network"), so lab and field stay the same.
class ModerationConfig {
  // ── Jury proceedings ──────────────────────────────────────────────

  /// Timeout before a juror must respond or be replaced.
  final Duration juryVoteTimeout;

  /// Minimum jurors per jury.
  final int juryMinSize;

  /// Maximum jurors: min([juryMaxSize], available × [juryMaxPercent]).
  final int juryMaxSize;

  /// Max. percent of available jurors (0.01 = 1%).
  final double juryMaxPercent;

  /// Required majority (0.667 = 2/3).
  final double juryMajority;

  /// Fallback: double threshold when fewer than [juryMinSize] available.
  final bool juryFallbackDoubleThreshold;

  // ── Report thresholds ──────────────────────────────────────────

  /// Number of reports in a category before a jury is triggered.
  /// Dynamically scalable — this is the base threshold.
  final int reportThresholdForJury;

  /// Max. reports per identity per day (spam protection).
  final int maxReportsPerIdentityPerDay;

  /// Escalation timeout: single post report → channel report.
  final Duration singlePostEscalationTimeout;

  // ── Bad Badge System ────────────────────────────────────────────

  /// Probation period after admin correction (level 1).
  final Duration badgeProbationLevel1;

  /// Probation period after admin correction (level 2).
  final Duration badgeProbationLevel2;

  // ── CSAM special procedure ────────────────────────────────────────

  /// Threshold stage 2 (temporary hiding): max([csamStage2Min], subscriber × [csamStage2Factor]).
  final int csamStage2Min;
  final double csamStage2Factor;

  /// Threshold stage 3 (permanent deletion): max([csamStage3Min], subscriber × [csamStage3Factor]).
  final int csamStage3Min;
  final double csamStage3Factor;

  /// Duration of temporary hiding (stage 2).
  final Duration csamTempHideDuration;

  /// Reporting cooldown after CSAM report (all categories).
  final Duration csamReporterCooldown;

  /// Strikes until CSAM reporting ban becomes permanent.
  final int csamMaxStrikes;

  // ── Reporter qualification ────────────────────────────────────────

  /// Minimum age of identity for standard reports.
  final Duration identityMinAge;

  /// Minimum age of identity for CSAM reports.
  final Duration identityMinAgeCSAM;

  /// Min. bidirectional conversation partners (CSAM).
  final int csamMinBidirectionalPartners;

  /// Min. received messages (CSAM).
  final int csamMinReceivedMessages;

  /// Min. long-term contacts (CSAM).
  final int csamMinLongtermContacts;

  /// When a contact qualifies as "long-term" (CSAM).
  final Duration csamLongtermContactAge;

  /// isAdult required for CSAM reports.
  final bool csamRequiresAdult;

  // ── Juror qualification ───────────────────────────────────────

  /// Minimum age of identity to serve as juror.
  final Duration jurorMinAge;

  /// Juror must have "I am over 18" enabled.
  final bool jurorRequiresAdult;

  /// Juror must have "Review channel reports" enabled.
  final bool jurorRequiresReviewEnabled;

  // ── Deterministic jury selection (§9.3.1a) ────────────────────

  /// Tolerance factor for verdict verification: a juror is accepted
  /// if within top (toleranceFactor × jurySize) closest to H.
  final int jurorSetToleranceFactor;

  /// Max replacement rounds for non-responding jurors.
  final int juryReplacementRounds;

  /// CSAM Stage 3 objection window before Tombstone is written.
  final Duration csamObjectionWindow;

  // ── Anti-Sybil ──────────────────────────────────────────────────
  //
  // ATTENTION S368 (05.09.2026): THESE TWO FIELDS NO LONGER CONTROL ANYTHING.
  //
  // Their only reader was `moderation/reachability_check.dart` or
  // `moderation/sybil_transport_validator.dart` — the DHT-based
  // anti-Sybil validation. It chose K validators from the DHT; on
  // this branch there has been no `lib/core/dht/` since the V3 teardown,
  // the classes had zero callers in `lib/`, and S368 deleted
  // them. `reachabilityMaxHops` and `reachabilityValidatorCount`
  // went with them, because they were read nowhere else.
  //
  // THESE TWO HERE HAVE REMAINED, and that is expressly NO
  // statement that they still do anything: `ipc_server.dart` puts
  // them into the response to `get_moderation_config`, and
  // `test/e2e/tests/moderation.spec.ts` reads them from there. A daemon
  // that reports `reachabilityEnabled: true` thereby claims today a
  // check that does not exist. Removing them changes the
  // IPC contract and an E2E test — that is a decision of the
  // owner and not cleanup work. Proposal:
  // `docs/v4-redesign/S368-VORLAGE-reachability-im-ipc-vertrag.md`.
  //
  // What REALLY limits the reporter qualification today stands in
  // `service/channel_moderation_service.dart`: report reception is restricted to
  // known contacts, and the file itself names that the
  // V4.1 qualification via registration age is unbuilt.

  /// Social Graph Reachability Check enabled.
  ///
  /// WITHOUT EFFECT since S368 — pure display value in the IPC contract, see
  /// the block above.
  final bool reachabilityEnabled;

  /// Percent of validators that must reach the reporter (0.60 = 60%).
  ///
  /// WITHOUT EFFECT since S368 — pure display value in the IPC contract.
  final double reachabilityThreshold;

  // ── Independence check ───────────────────────────────────────

  /// Threshold for "connected": max([independenceMinGroupSize], totalUsers × [independenceGroupFactor]).
  final int independenceMinGroupSize;
  final double independenceGroupFactor;

  /// Direct contacts are always considered connected.
  final bool directContactsAlwaysConnected;

  // ── Squatting protection ────────────────────────────────────────────

  /// Minimum age of identity for channel creation.
  final Duration channelCreationMinAge;

  // ── Anonymous polls (§11.4.6) ───────────────────────────────────────

  /// Max random send delay for anonymous poll votes so arrival order does
  /// not hint at the voter (timing analysis, §11.4.6). Zero disables.
  final Duration anonVoteJitterMax;

  const ModerationConfig({
    // Jury
    this.juryVoteTimeout = const Duration(days: 2),
    this.juryMinSize = 5,
    this.juryMaxSize = 11,
    this.juryMaxPercent = 0.01,
    this.juryMajority = 2.0 / 3.0,
    this.juryFallbackDoubleThreshold = true,
    // Report thresholds
    this.reportThresholdForJury = 3,
    this.maxReportsPerIdentityPerDay = 5,
    this.singlePostEscalationTimeout = const Duration(days: 7),
    // Bad Badge
    this.badgeProbationLevel1 = const Duration(days: 30),
    this.badgeProbationLevel2 = const Duration(days: 90),
    // CSAM
    this.csamStage2Min = 10,
    this.csamStage2Factor = 0.05,
    this.csamStage3Min = 20,
    this.csamStage3Factor = 0.10,
    this.csamTempHideDuration = const Duration(days: 14),
    this.csamReporterCooldown = const Duration(days: 7),
    this.csamMaxStrikes = 3,
    // Reporter qualification
    this.identityMinAge = const Duration(days: 7),
    this.identityMinAgeCSAM = const Duration(days: 30),
    this.csamMinBidirectionalPartners = 10,
    this.csamMinReceivedMessages = 100,
    this.csamMinLongtermContacts = 3,
    this.csamLongtermContactAge = const Duration(days: 14),
    this.csamRequiresAdult = true,
    // Juror qualification
    this.jurorMinAge = const Duration(days: 7),
    this.jurorRequiresAdult = true,
    this.jurorRequiresReviewEnabled = true,
    // Deterministic jury selection
    this.jurorSetToleranceFactor = 2,
    this.juryReplacementRounds = 2,
    this.csamObjectionWindow = const Duration(days: 14),
    // Anti-Sybil
    this.reachabilityEnabled = true,
    this.reachabilityThreshold = 0.60,
    // Independence
    this.independenceMinGroupSize = 50,
    this.independenceGroupFactor = 0.05,
    this.directContactsAlwaysConnected = true,
    // Squatting
    this.channelCreationMinAge = const Duration(days: 7),
    // Anonymous polls
    this.anonVoteJitterMax = const Duration(seconds: 30),
  });

  /// Production configuration with the values from docs/CHANNELS.md.
  factory ModerationConfig.production() => const ModerationConfig();

  // ── Calculation methods ─────────────────────────────────────────

  /// Calculates the independence threshold based on total user count.
  /// Groups/channels with fewer members than this value are considered "connected".
  int independenceThreshold(int totalUsers) {
    final dynamic = (totalUsers * independenceGroupFactor).ceil();
    return dynamic > independenceMinGroupSize ? dynamic : independenceMinGroupSize;
  }

  /// Calculates the max. jury size based on available jurors.
  int effectiveJurySize(int availableJurors) {
    final maxFromPercent = (availableJurors * juryMaxPercent).floor();
    final cap = maxFromPercent < juryMaxSize ? maxFromPercent : juryMaxSize;
    return cap < juryMinSize ? juryMinSize : cap;
  }

  /// Whether enough jurors are available for a jury.
  bool canFormJury(int availableJurors) => availableJurors >= juryMinSize;

  /// CSAM stage 2 threshold based on subscriber count.
  int csamStage2Threshold(int subscriberCount) {
    final dynamic = (subscriberCount * csamStage2Factor).ceil();
    return dynamic > csamStage2Min ? dynamic : csamStage2Min;
  }

  /// CSAM stage 3 threshold based on subscriber count.
  int csamStage3Threshold(int subscriberCount) {
    final dynamic = (subscriberCount * csamStage3Factor).ceil();
    return dynamic > csamStage3Min ? dynamic : csamStage3Min;
  }

  /// Whether a jury vote has the required majority.
  ///
  /// NOTE: For resolving a jury verdict, [totalVotes] must be the
  /// **nominal** jury size (number of selected jurors), never the number
  /// of responders — see [juryApproved] / architecture §9.3.4.
  bool hasJuryMajority(int votesFor, int totalVotes) {
    if (totalVotes == 0) return false;
    return votesFor / totalVotes >= juryMajority;
  }

  /// Hard quorum (architecture §9.3.4): minimum number of approvals
  /// required for a jury verdict, computed against the **nominal** jury
  /// size (number of selected jurors). Rejections, abstentions and
  /// timeouts never lower the bar.
  ///
  /// Production (majority 2/3, 5 jurors) → 4 approvals.
  int juryHardQuorum(int nominalJurySize) =>
      (juryMajority * nominalJurySize).ceil();

  /// Whether a jury verdict is approved under the hard quorum
  /// (architecture §9.3.4). [nominalJurySize] is the number of selected
  /// jurors, NOT the number of jurors that responded.
  bool juryApproved({required int approvals, required int nominalJurySize}) =>
      nominalJurySize > 0 && approvals >= juryHardQuorum(nominalJurySize);

  /// Whether a juror timeout has expired.
  bool isJuryVoteExpired(DateTime voteSentAt) {
    return DateTime.now().difference(voteSentAt) >= juryVoteTimeout;
  }

  /// Whether a CSAM temporary hide has expired (channel can be shown again).
  bool isCsamTempHideExpired(DateTime hiddenSince) {
    return DateTime.now().difference(hiddenSince) >= csamTempHideDuration;
  }

  /// Whether the single post escalation is due.
  bool isSinglePostEscalationDue(DateTime reportedAt) {
    return DateTime.now().difference(reportedAt) >= singlePostEscalationTimeout;
  }

  /// Whether a badge probation has expired (badge can be removed).
  bool isProbationComplete(int badgeLevel, DateTime correctionAt) {
    final probation = badgeLevel <= 1 ? badgeProbationLevel1 : badgeProbationLevel2;
    return DateTime.now().difference(correctionAt) >= probation;
  }

  @override
  String toString() => 'ModerationConfig('
      'jury: $juryMinSize-$juryMaxSize, '
      'timeout: ${juryVoteTimeout.inSeconds}s, '
      'csam2: $csamStage2Min, csam3: $csamStage3Min, '
      'reachability: ${reachabilityEnabled ? "ON" : "OFF"})';
}

/// The 6 report categories.
enum ReportCategory {
  /// Channel marked as safe for work, but contains NSFW content.
  notSafeForWork,

  /// Content does not match the channel description.
  falseContent,

  /// Offers/trade of illegal substances.
  illegalDrugs,

  /// Offers/trade of illegal weapons.
  illegalWeapons,

  /// Child sexual abuse material — special procedure (no jury).
  illegalCSAM,

  /// Other illegal content.
  illegalOther,
}

/// Jury voting options.
enum JuryVote {
  approve,
  reject,
  abstain,
}

/// Jury consequence based on category.
enum JuryConsequence {
  /// Channel is reclassified as NSFW.
  reclassifyNsfw,

  /// Channel receives Bad Badge.
  addBadBadge,

  /// Channel is deleted (tombstone).
  deleteChannel,

  /// No action.
  noAction,
}

/// Determines the consequence of a successful jury decision.
JuryConsequence consequenceForCategory(ReportCategory category) {
  switch (category) {
    case ReportCategory.notSafeForWork:
      return JuryConsequence.reclassifyNsfw;
    case ReportCategory.falseContent:
      return JuryConsequence.addBadBadge;
    case ReportCategory.illegalDrugs:
    case ReportCategory.illegalWeapons:
    case ReportCategory.illegalOther:
      return JuryConsequence.deleteChannel;
    case ReportCategory.illegalCSAM:
      // CSAM has special procedure, no standard jury
      return JuryConsequence.noAction;
  }
}

/// The numbers of the case and its jury (v4_2 §16.4 "Numeric parameters of
/// the procedure", "The case", "Jury selection", "Verifiability of the
/// selection"; moderation block B5, S443). Every value here is the same in
/// the live and the beta network (§16.4 "Beta network": "Every other value
/// of the table above is the same in both networks"). The older fields of
/// [ModerationConfig] predate D-146 and are not used by the case.
abstract final class CaseRules {
  /// Trigger threshold `min(50, max(5, registrations × 0.005))`.
  static const int thresholdFloor = 5;
  static const int thresholdCeiling = 50;
  static const double thresholdRate = 0.005;

  /// Jury size `min(11, max(5, candidates × 0.01))`.
  static const int juryFloor = 5;
  static const int juryCeiling = 11;
  static const double juryRate = 0.01;

  /// "Tolerance check: signer accepted if among the 2 × `jurySize`
  /// XOR-nearest candidates to the selection point".
  static const int toleranceFactor = 2;

  /// "Replacement rounds: only as long as ≥ 5 seats are open".
  static const int minOpenSeats = 5;

  /// The smallest and largest number of reports a case can carry: the
  /// floor halved (continuation of a tombstoned channel) and the ceiling
  /// doubled (fewer than 5 candidates). A checker that cannot recount the
  /// registry checks the carried count against this band only, as it does
  /// with `jurySize` (§16.4 "only plausibility is checked locally").
  static const int carriedReportsAtLeast = (thresholdFloor + 1) ~/ 2;
  static const int carriedReportsAtMost = 2 * thresholdCeiling;

  /// The trigger threshold for [registrations] registrations of the
  /// channel's language. `registrations × 0.005` is rounded UP: a tally
  /// "reaches" 6.2 only at 7. [fewCandidates]: doubling with fewer than 5
  /// available jury candidates; [continuesTombstoned]: halving (rounded
  /// up) for a channel that continues a tombstoned one (identical
  /// evidence-post hashes, within the limit of §16.4) — not cumulative,
  /// so it is a flag, not a count.
  static int threshold(int registrations,
      {bool fewCandidates = false, bool continuesTombstoned = false}) {
    if (registrations < 0) throw ArgumentError.value(registrations);
    var t = (registrations * thresholdRate - 1e-9).ceil();
    if (t < thresholdFloor) t = thresholdFloor;
    if (t > thresholdCeiling) t = thresholdCeiling;
    if (fewCandidates) t *= 2;
    if (continuesTombstoned) t = (t + 1) ~/ 2;
    return t;
  }

  /// The nominal jury size for [candidates] candidates, `null` below 5
  /// ("Below 5 candidates, no jury is formed"). `candidates × 0.01` is
  /// rounded DOWN, as [ModerationConfig.effectiveJurySize] did: 5 up to
  /// 599 candidates, 6 from 600, 11 from 1,100.
  static int? jurySize(int candidates) {
    if (candidates < juryFloor) return null;
    var n = (candidates * juryRate + 1e-9).floor();
    if (n < juryFloor) n = juryFloor;
    if (n > juryCeiling) n = juryCeiling;
    return n;
  }

  /// "Quorum: 2/3 of the nominal jury size, rounded up (5 jurors → 4
  /// approvals)".
  static int quorum(int nominalJurySize) => (2 * nominalJurySize + 2) ~/ 3;

  /// `jurySize` as a checker sees it in a case: plausible, not recomputed.
  static bool plausibleJurySize(int n) => n >= juryFloor && n <= juryCeiling;
}
