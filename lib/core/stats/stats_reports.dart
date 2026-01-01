/// The value groups of the network statistics (v4_2 §25.4–§25.9) that are
/// more than one number: each a state read when someone looks, carried
/// over IPC as its own JSON object.
///
/// Every class reads a missing key with a default and every group is
/// optional in [NetworkStats]: a GUI facing an older daemon simply does not
/// get the group and does not show it (§25.2 rule 4, "show nothing that is
/// not substantiated").
library;

int _i(Map<String, dynamic> j, String k) => (j[k] as num?)?.toInt() ?? 0;
int? _n(Map<String, dynamic> j, String k) => (j[k] as num?)?.toInt();

/// §25.4 "Address families": the families the node holds a socket for, and
/// the answering neighbours per family.
class AddressFamilies {
  final bool socket4;
  final bool socket6;
  final int answering4;
  final int answering6;

  const AddressFamilies({
    required this.socket4,
    required this.socket6,
    required this.answering4,
    required this.answering6,
  });

  Map<String, dynamic> toJson() => {
        'socket4': socket4,
        'socket6': socket6,
        'answering4': answering4,
        'answering6': answering6,
      };

  static AddressFamilies fromJson(Map<String, dynamic> j) => AddressFamilies(
        socket4: j['socket4'] as bool? ?? false,
        socket6: j['socket6'] as bool? ?? false,
        answering4: _i(j, 'answering4'),
        answering6: _i(j, 'answering6'),
      );
}

/// §25.4 "History": one entry per change of the readiness state or of the
/// number of answering neighbours.
class HistoryPoint {
  final DateTime at;
  final String state;
  final int answering;

  const HistoryPoint(this.at, this.state, this.answering);

  List<Object> toJson() => [at.millisecondsSinceEpoch, state, answering];

  static HistoryPoint? fromJson(Object? j) {
    if (j is! List || j.length < 3) return null;
    final ms = j[0], state = j[1], n = j[2];
    if (ms is! num || state is! String || n is! num) return null;
    return HistoryPoint(
        DateTime.fromMillisecondsSinceEpoch(ms.toInt()), state, n.toInt());
  }
}

/// The cover-share tiers of §25.5 (S461 E-14 O-2 b, E-20 G-2 b): "high" from
/// a measured share above one half, otherwise "reduced". Never a percentage.
const kCoverTierHigh = 'high';
const kCoverTierReduced = 'reduced';

/// "High" from a share above this (S461 E-20 G-2 b).
const double kCoverHighAbove = 0.5;

/// §25.5 "Cover share", "Payload share", "Cover rate".
class CoverReport {
  /// [kCoverTierHigh] or [kCoverTierReduced]; `null` while no packet was
  /// sent today — no share without a measurement.
  final String? tier;

  /// The mean that applies now (`R_cover` or `R_metered`, §5.2, §5.3).
  final int meanSeconds;
  final bool metered;

  /// Empty packets are reduced (§12.7).
  final bool emptyReduced;

  const CoverReport({
    required this.tier,
    required this.meanSeconds,
    required this.metered,
    required this.emptyReduced,
  });

  /// The tier of [coverPackets] among [allPackets]; `null` without packets.
  static String? tierOf(int coverPackets, int allPackets) {
    if (allPackets <= 0) return null;
    return coverPackets / allPackets > kCoverHighAbove
        ? kCoverTierHigh
        : kCoverTierReduced;
  }

  Map<String, dynamic> toJson() => {
        if (tier != null) 'tier': tier,
        'meanSeconds': meanSeconds,
        'metered': metered,
        'emptyReduced': emptyReduced,
      };

  static CoverReport fromJson(Map<String, dynamic> j) {
    final t = j['tier'];
    return CoverReport(
      tier: t == kCoverTierHigh || t == kCoverTierReduced ? t as String : null,
      meanSeconds: _i(j, 'meanSeconds'),
      metered: j['metered'] as bool? ?? false,
      emptyReduced: j['emptyReduced'] as bool? ?? false,
    );
  }
}

/// One megabyte as the view counts it (1024 × 1024 B, like every byte value
/// on the statistics page).
const int kBytesPerMb = 1024 * 1024;

/// The standing traffic of the day in whole megabytes, rounded down
/// (S462 E-3 "F6 a"): "Bytes sent (today)" and an exact standing figure
/// side by side would give the exact cover share from a screenshot — the
/// figure §25.5 keeps out of bug reports. Rounded down, not to the nearest:
/// with the metered bound (`R_metered`, about 1.6 MB a day, §5.6) rounding
/// to the nearest would show 2 MB "of at most 1.6 MB" for a day that stayed
/// within its bound.
int standingWholeMb(int bytes) => bytes <= 0 ? 0 : bytes ~/ kBytesPerMb;

/// [standingWholeMb] as shown and logged: `"<n> MB"`, never a fraction.
String formatStandingMb(int bytes) => '${standingWholeMb(bytes)} MB';

/// A day the collector closed (S462 measurement line, G-1 a and G-2 b): the
/// standing traffic of that day against the §5.6 bound of the situation at
/// the close, and the cover tier measured over that day.
///
/// Deliberately without the packets sent: standing traffic and all packets
/// together would give the exact cover share, and the log tail travels
/// into a `LogReport` (§25.5 — never an exact figure where it can travel
/// into a bug report).
class StatsClosedDay {
  final DateTime day;
  final int standing;

  /// `null`: no delivery layer at the close (no bound known).
  final int? bound;

  /// [kCoverTierHigh] / [kCoverTierReduced]; `null`: no packet sent.
  final String? coverTier;

  const StatsClosedDay({
    required this.day,
    required this.standing,
    required this.bound,
    required this.coverTier,
  });

  /// The log line (English, no address, no identifier, no share). The
  /// standing traffic in whole MB rounded down, as the view shows it: the
  /// log tail travels into a `LogReport` ([formatStandingMb]).
  String get logLine {
    final d = '${day.year.toString().padLeft(4, '0')}-'
        '${day.month.toString().padLeft(2, '0')}-'
        '${day.day.toString().padLeft(2, '0')}';
    return 'network statistics: day $d closed: standing traffic '
        '${formatStandingMb(standing)} (whole MB, rounded down) '
        'of at most ${bound == null ? 'unknown' : '$bound B'} (G-1 a), '
        'cover tier ${coverTier ?? 'none'} (G-2 b)';
  }
}

/// One sub-budget of the durable-object class (§25.8).
class DurableBudget {
  final int bytes;
  final int limit;
  final int trimmed;

  /// Age in days of the newest object still held (§16.0); `null`: none.
  final int? newestHeldAgeDays;

  const DurableBudget(
      {required this.bytes,
      required this.limit,
      required this.trimmed,
      this.newestHeldAgeDays});

  Map<String, dynamic> toJson() => {
        'bytes': bytes,
        'limit': limit,
        'trimmed': trimmed,
        if (newestHeldAgeDays != null) 'newestHeldAgeDays': newestHeldAgeDays,
      };

  static DurableBudget fromJson(Map<String, dynamic> j) => DurableBudget(
        bytes: _i(j, 'bytes'),
        limit: _i(j, 'limit'),
        trimmed: _i(j, 'trimmed'),
        newestHeldAgeDays: _n(j, 'newestHeldAgeDays'),
      );
}

/// The per-class index of §25.8: entries, and bytes where the store keeps
/// them (`null` otherwise — not shown).
class DurableClassIndex {
  final int channel;
  final int entries;
  final int? bytes;

  const DurableClassIndex(this.channel, this.entries, this.bytes);

  Map<String, dynamic> toJson() => {
        'channel': channel,
        'entries': entries,
        if (bytes != null) 'bytes': bytes,
      };

  static DurableClassIndex fromJson(Map<String, dynamic> j) =>
      DurableClassIndex(_i(j, 'channel'), _i(j, 'entries'), _n(j, 'bytes'));
}

/// The verification states of §25.8 (`mycelium/lib/durable_verification.dart`).
const kVerificationComplete = 'complete';
const kVerificationDiverging = 'diverging';
const kVerificationUnknown = 'unknown';

/// The object kinds §25.8 lists, as JSON names.
const kDurableKindDirectory = 'directory';
const kDurableKindRegistration = 'registration';
const kDurableKindCase = 'case';
const kDurableKindVote = 'vote';
const kDurableKindTombstone = 'tombstone';
const kDurableKindCsam = 'csam';
const kDurableKindCrash = 'crash';
const kDurableKindFeature = 'feature';

/// §25.8 Section 5 — the durable-object class (moderation channel).
class DurableReport {
  /// Phones hold the channel in part: no sub-budget bars (§25.8).
  final bool phone;
  final int totalBytes;
  final int totalLimit;
  final DurableBudget directory;
  final DurableBudget deadline;
  final DurableBudget rolling;

  /// Kind name (`kDurableKind…`) → objects held.
  final Map<String, int> byKind;
  final List<DurableClassIndex> index;
  final int held;
  final int notHeld;

  /// Answers at the current edge; `null` before the first answer.
  final int? sameAnswers;
  final int? differentAnswers;

  /// One of `kVerification…`.
  final String verification;

  const DurableReport({
    required this.phone,
    required this.totalBytes,
    required this.totalLimit,
    required this.directory,
    required this.deadline,
    required this.rolling,
    required this.byKind,
    required this.index,
    required this.held,
    required this.notHeld,
    required this.sameAnswers,
    required this.differentAnswers,
    required this.verification,
  });

  Map<String, dynamic> toJson() => {
        'phone': phone,
        'totalBytes': totalBytes,
        'totalLimit': totalLimit,
        'directory': directory.toJson(),
        'deadline': deadline.toJson(),
        'rolling': rolling.toJson(),
        'byKind': byKind,
        'index': [for (final c in index) c.toJson()],
        'held': held,
        'notHeld': notHeld,
        if (sameAnswers != null) 'sameAnswers': sameAnswers,
        if (differentAnswers != null) 'differentAnswers': differentAnswers,
        'verification': verification,
      };

  static DurableReport fromJson(Map<String, dynamic> j) {
    Map<String, dynamic> m(String k) =>
        j[k] is Map ? Map<String, dynamic>.from(j[k] as Map) : const {};
    final v = j['verification'];
    return DurableReport(
      phone: j['phone'] as bool? ?? false,
      totalBytes: _i(j, 'totalBytes'),
      totalLimit: _i(j, 'totalLimit'),
      directory: DurableBudget.fromJson(m('directory')),
      deadline: DurableBudget.fromJson(m('deadline')),
      rolling: DurableBudget.fromJson(m('rolling')),
      byKind: {
        for (final e in m('byKind').entries)
          if (e.value is num) e.key: (e.value as num).toInt(),
      },
      index: [
        for (final c in j['index'] as List<dynamic>? ?? const [])
          if (c is Map) DurableClassIndex.fromJson(Map<String, dynamic>.from(c)),
      ],
      held: _i(j, 'held'),
      notHeld: _i(j, 'notHeld'),
      sameAnswers: _n(j, 'sameAnswers'),
      differentAnswers: _n(j, 'differentAnswers'),
      verification: v == kVerificationComplete || v == kVerificationDiverging
          ? v as String
          : kVerificationUnknown,
    );
  }
}

/// NAT kinds of §25.9, from evidence only.
const kNatOpen = 'open'; // the open check found the data port open (§8.1)
const kNatMapped = 'mapped'; // the own router granted a mapping/pinhole (§7.3)
const kNatCarrier = 'carrier'; // IPv4 evidenced behind CGNAT/DS-Lite
const kNatTranslated = 'translated'; // a family needs keep-alive (§8.1)
const kNatKinds = <String>{kNatOpen, kNatMapped, kNatCarrier, kNatTranslated};

/// §25.9 Plane D diagnostics besides the router answer ([RouterReport]).
class PlaneDReport {
  /// One of [kNatKinds]; `null`: no evidence yet.
  final String? natKind;

  /// The own address as a neighbour outside the own segment saw it (§17.3),
  /// or the outer end of a granted mapping; `null`: not learned.
  final String? publicAddress;
  final int? publicPort;

  /// Inbound reachability evidenced (§22.5.2): reachable for calls.
  final bool callable;

  /// Active D-sessions (1:1 call, group call) and the longest's duration.
  final int sessions;
  final Duration? longestSession;

  const PlaneDReport({
    this.natKind,
    this.publicAddress,
    this.publicPort,
    required this.callable,
    required this.sessions,
    this.longestSession,
  });

  Map<String, dynamic> toJson() => {
        if (natKind != null) 'natKind': natKind,
        if (publicAddress != null) 'address': publicAddress,
        if (publicPort != null) 'port': publicPort,
        'callable': callable,
        'sessions': sessions,
        if (longestSession != null)
          'longestSessionSeconds': longestSession!.inSeconds,
      };

  static PlaneDReport fromJson(Map<String, dynamic> j) {
    final s = _n(j, 'longestSessionSeconds');
    final k = j['natKind'];
    return PlaneDReport(
      natKind: kNatKinds.contains(k) ? k as String : null,
      publicAddress: j['address'] as String?,
      publicPort: _n(j, 'port'),
      callable: j['callable'] as bool? ?? false,
      sessions: _i(j, 'sessions'),
      longestSession: s == null ? null : Duration(seconds: s),
    );
  }
}
