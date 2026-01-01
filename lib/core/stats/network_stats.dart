import 'dart:io';

import 'package:cleona/core/stats/stats_reports.dart';

export 'package:cleona/core/stats/stats_reports.dart';

/// The IPC keys that once existed and that must NOT BE REUSED.
///
/// ── WHAT THIS LIST IS FOR ───────────────────────────────────────────
///
/// `toJson`/`fromJson` cross the boundary between two separately
/// SHIPPED artefacts (GUI and daemon). A dropped key
/// is harmless: an old GUI reads it with its default value and shows
/// 0 — exactly what it showed since the CUT anyway, because the writer
/// was gone.
///
/// REUSE IS DANGEROUS. If a future field again carries the name
/// `directConnections`, but a different meaning, then
/// an old GUI reads the new number as the old one — and shows a
/// measurement that measures something other than its label says. That
/// cannot be noticed by reading, because both sides are consistent
/// on their own.
///
/// S461 (v4_2 §25.4–§25.9 built): the tiles of the replaced V4.1 layer
/// (entry records, slots, assembler, control queue, blind placements) fell
/// with their names, so did `dbSizeBytes` (it measured the wrong files,
/// B-2; now `profileDataBytes`), `messagesRelayed`/`relayDataVolume` (never
/// fed under mycelium, B-1; now `forwarded`) and `deliveryCounters` (an old
/// GUI would have shown its V4.1 tiles at 0 under it; now `layerCounters`).
///
/// `smoke_network_stats` checks that none of these names reappears in `toJson`.
const List<String> kRetiredStatsJsonKeys = <String>[
  'activePeerCount',
  'totalKnownPeers',
  'idPowVerifiedPeers',
  'idPowNoncePeers',
  'idSelfVerifyOk',
  'idSelfVerifyMiss',
  'poolDropsRate',
  'poolDropsRelay',
  'natType',
  'publicIp',
  'publicPort',
  'dhtMaintenanceBytes',
  'fragmentsStored',
  'storageUsedBytes',
  'directConnections',
  'relayBytes',
  'routingTableSize',
  'avgLatencyMs',
  'minLatencyMs',
  'maxLatencyMs',
  'peerLatencies',
  'kBucketStats',
  'upnpStatus',
  'pcpStatus',
  'upnpRouterInfo',
  // S461:
  'entryRecords',
  'slotsEmitted',
  'slotsSkipped',
  'slotsFailed',
  'harvestRuns',
  'lookupRuns',
  'payloadsAssembled',
  'payloadsOpened',
  'openTransfers',
  'piecesDiscarded',
  'controlQueueDepth',
  'controlQueueMax',
  'droppedControl',
  'droppedEphemeral',
  'controlFailures',
  'messagesRelayed',
  'relayDataVolume',
  'storedCells',
  'storedEvicted',
  'blindHeld',
  'blindEvicted',
  'blindRefused',
  'dbSizeBytes',
  'nodeGauges',
  'deliveryCounters',
];

/// Every packet on the data port is 1200 B (v4_2 §4.2, §11.1, §5.6).
const int kWirePacketBytes = 1200;

/// §25.4 "answering neighbours against the optimum of 32".
const int kNeighbourOptimum = 32;

/// §25.4 "History": one time series of 720 entries.
const int kHistoryEntries = 720;

/// The own sends whose latency the median is taken over.
const int kLatencySamples = 100;

/// The network statistics as the UI shows them — v4_2 §25.4–§25.9, one
/// field group per section.
///
/// EVERY FIELD HAS A NAMED WRITER in [NetworkStatsCollector]; a group that
/// has no source on this device is `null` and the view does not show it
/// (§25.2 rule 4: "show nothing that is not substantiated"). A ZERO THAT
/// LOOKS LIKE A MEASUREMENT IS WORSE THAN A MISSING NUMBER (owner,
/// 01.09.2026, S360).
class NetworkStats {
  // ── §25.4 Readiness and delivery layer ─────────────────────────────
  final Duration uptime;
  final bool isRunning;

  /// Time in the current readiness state; `null` before the first state.
  final Duration? timeInState;

  /// Installation → first `ready`; `null` while not reached or not
  /// measurable (the identity is older than this counter).
  final Duration? settlingTime;

  /// Whether the settling time can still be measured — `false` for an
  /// identity installed before the counter existed (no claim, §25.2 rule 4).
  final bool settlingMeasurable;

  /// Median of the own `in transit` → `delivered` latencies, and over how
  /// many sends; `null`/0 before the first acknowledged send.
  final Duration? latencyMedian;
  final int latencyCount;

  final AddressFamilies? families;

  /// One of `kConnectionTypes` (`uplink_state.dart`); `null`: unknown.
  final String? connectionType;

  /// Oldest first, at most [kHistoryEntries].
  final List<HistoryPoint> history;

  // ── §25.5 Own traffic ──────────────────────────────────────────────
  final int bytesSentTotal;
  final int bytesReceivedTotal;
  final int bytesSentToday;
  final int bytesReceivedToday;
  final int packetsSent;
  final int packetsReceived;
  final int transmissionsSent;
  final int transmissionsReceived;
  final int messagesSent;
  final int messagesReceived;
  final CoverReport? cover;

  /// Standing traffic today (cover stream + keep-alive) and its upper bound
  /// for the current situation (§5.6; S461 E-21 G-1 a). Bound `null`: no
  /// delivery layer — the line is not shown.
  final int standingToday;
  final int? standingBound;

  /// The two counts the cover tier is measured from today (S461 E-20 G-2 b:
  /// "high" above a measured one half). IPC only, for the measurement of
  /// the tier against its share (S462): the view shows the tier, never the
  /// share, and [reportMetrics] carries neither count (§25.5 — an exact
  /// figure would travel into bug reports).
  final int coverPacketsToday;
  final int packetsSentToday;

  // ── §25.6 Contribution ─────────────────────────────────────────────
  final int? postBoxHeld;
  final int postBoxBound;
  final int? bulkUsed;
  final int bulkBudget;
  final int forwarded;
  final int refused;

  /// Three numbers (§25.6, S461 E-20 G-3 b): the bulk cache evicted oldest
  /// first and the post box at its bound per day value are capacity
  /// signals; the post box expired after 7 days is normal operation.
  final int bulkEvicted;
  final int postBoxEvicted;
  final int postBoxExpired;

  /// D-40: parked cells lost unopened (`mycelium/lib/parked.dart`).
  final int parkedLost;

  /// §25.3: `messages.db` with its journals and the delivery layer's files.
  final int profileDataBytes;

  /// Whether the 4.2 delivery layer (`mycelium/`) supplied its counters.
  final bool layerCounters;

  // ── §25.7 Neighbours ───────────────────────────────────────────────
  final List<NeighbourRow> neighbours;
  final NeighbourAggregates? neighbourAggregates;

  // ── §25.8 Durable-object class ─────────────────────────────────────
  final DurableReport? durable;

  // ── §25.9 Plane D ──────────────────────────────────────────────────
  final RouterReport? router;
  final PlaneDReport? planeD;

  const NetworkStats({
    this.uptime = Duration.zero,
    this.isRunning = false,
    this.timeInState,
    this.settlingTime,
    this.settlingMeasurable = false,
    this.latencyMedian,
    this.latencyCount = 0,
    this.families,
    this.connectionType,
    this.history = const [],
    this.bytesSentTotal = 0,
    this.bytesReceivedTotal = 0,
    this.bytesSentToday = 0,
    this.bytesReceivedToday = 0,
    this.packetsSent = 0,
    this.packetsReceived = 0,
    this.transmissionsSent = 0,
    this.transmissionsReceived = 0,
    this.messagesSent = 0,
    this.messagesReceived = 0,
    this.cover,
    this.standingToday = 0,
    this.standingBound,
    this.coverPacketsToday = 0,
    this.packetsSentToday = 0,
    this.postBoxHeld,
    this.postBoxBound = 0,
    this.bulkUsed,
    this.bulkBudget = 0,
    this.forwarded = 0,
    this.refused = 0,
    this.bulkEvicted = 0,
    this.postBoxEvicted = 0,
    this.postBoxExpired = 0,
    this.parkedLost = 0,
    this.profileDataBytes = 0,
    this.layerCounters = false,
    this.neighbours = const [],
    this.neighbourAggregates,
    this.durable,
    this.router,
    this.planeD,
  });

  Map<String, dynamic> toJson() => {
        'uptimeSeconds': uptime.inSeconds,
        'isRunning': isRunning,
        if (timeInState != null) 'stateSeconds': timeInState!.inSeconds,
        if (settlingTime != null) 'settlingSeconds': settlingTime!.inSeconds,
        'settlingMeasurable': settlingMeasurable,
        if (latencyMedian != null) 'latencyMedianMs': latencyMedian!.inMilliseconds,
        'latencyCount': latencyCount,
        if (families != null) 'families': families!.toJson(),
        if (connectionType != null) 'connectionType': connectionType,
        'history': [for (final h in history) h.toJson()],
        'bytesSentTotal': bytesSentTotal,
        'bytesReceivedTotal': bytesReceivedTotal,
        'bytesSentToday': bytesSentToday,
        'bytesReceivedToday': bytesReceivedToday,
        'packetsSent': packetsSent,
        'packetsReceived': packetsReceived,
        'transmissionsSent': transmissionsSent,
        'transmissionsReceived': transmissionsReceived,
        'messagesSent': messagesSent,
        'messagesReceived': messagesReceived,
        if (cover != null) 'cover': cover!.toJson(),
        'standingToday': standingToday,
        if (standingBound != null) 'standingBound': standingBound,
        'coverPacketsToday': coverPacketsToday,
        'packetsSentToday': packetsSentToday,
        if (postBoxHeld != null) 'postBoxHeld': postBoxHeld,
        'postBoxBound': postBoxBound,
        if (bulkUsed != null) 'bulkUsed': bulkUsed,
        'bulkBudget': bulkBudget,
        'forwarded': forwarded,
        'refused': refused,
        'bulkEvicted': bulkEvicted,
        'postBoxEvicted': postBoxEvicted,
        'postBoxExpired': postBoxExpired,
        'parkedLost': parkedLost,
        'profileDataBytes': profileDataBytes,
        'layerCounters': layerCounters,
        'neighbours': [for (final n in neighbours) n.toJson()],
        if (neighbourAggregates != null)
          'neighbourAggregates': neighbourAggregates!.toJson(),
        if (durable != null) 'durable': durable!.toJson(),
        if (router != null) 'router': router!.toJson(),
        if (planeD != null) 'planeD': planeD!.toJson(),
      };

  /// ── WHY EVERY FIELD HAS A DEFAULT VALUE AND THERE IS NO VERSION
  ///    FIELD ───────────────────────────────────────────────────────────
  ///
  /// GUI and daemon are separately shipped artefacts. **Old GUI, new
  /// daemon:** the dropped keys are missing and read as 0, their tiles
  /// hidden behind flags that are missing too. **New GUI, old daemon:** the
  /// new groups are missing and not shown. Both halves come from the SAME
  /// release (`release-build.sh` builds them from one tree); the mixed case
  /// is a half-applied update, not a permanent state. What follows from
  /// this is at [kRetiredStatsJsonKeys]: the dropped NAMES are burnt.
  static NetworkStats fromJson(Map<String, dynamic> json) {
    int i(String k) => (json[k] as num?)?.toInt() ?? 0;
    int? n(String k) => (json[k] as num?)?.toInt();
    Map<String, dynamic>? m(String k) =>
        json[k] is Map ? Map<String, dynamic>.from(json[k] as Map) : null;
    Duration? secs(String k) => n(k) == null ? null : Duration(seconds: n(k)!);
    return NetworkStats(
      uptime: Duration(seconds: i('uptimeSeconds')),
      isRunning: json['isRunning'] as bool? ?? false,
      timeInState: secs('stateSeconds'),
      settlingTime: secs('settlingSeconds'),
      settlingMeasurable: json['settlingMeasurable'] as bool? ?? false,
      latencyMedian: n('latencyMedianMs') == null
          ? null
          : Duration(milliseconds: n('latencyMedianMs')!),
      latencyCount: i('latencyCount'),
      families: m('families') == null
          ? null
          : AddressFamilies.fromJson(m('families')!),
      connectionType: json['connectionType'] as String?,
      history: [
        for (final h in json['history'] as List<dynamic>? ?? const [])
          ?HistoryPoint.fromJson(h),
      ],
      bytesSentTotal: i('bytesSentTotal'),
      bytesReceivedTotal: i('bytesReceivedTotal'),
      bytesSentToday: i('bytesSentToday'),
      bytesReceivedToday: i('bytesReceivedToday'),
      packetsSent: i('packetsSent'),
      packetsReceived: i('packetsReceived'),
      transmissionsSent: i('transmissionsSent'),
      transmissionsReceived: i('transmissionsReceived'),
      messagesSent: i('messagesSent'),
      messagesReceived: i('messagesReceived'),
      cover: m('cover') == null ? null : CoverReport.fromJson(m('cover')!),
      standingToday: i('standingToday'),
      standingBound: n('standingBound'),
      coverPacketsToday: i('coverPacketsToday'),
      packetsSentToday: i('packetsSentToday'),
      postBoxHeld: n('postBoxHeld'),
      postBoxBound: i('postBoxBound'),
      bulkUsed: n('bulkUsed'),
      bulkBudget: i('bulkBudget'),
      forwarded: i('forwarded'),
      refused: i('refused'),
      bulkEvicted: i('bulkEvicted'),
      postBoxEvicted: i('postBoxEvicted'),
      postBoxExpired: i('postBoxExpired'),
      parkedLost: i('parkedLost'),
      profileDataBytes: i('profileDataBytes'),
      layerCounters: json['layerCounters'] as bool? ?? false,
      neighbours: [
        for (final r in json['neighbours'] as List<dynamic>? ?? const [])
          NeighbourRow.fromJson(r as Map<String, dynamic>),
      ],
      neighbourAggregates: m('neighbourAggregates') == null
          ? null
          : NeighbourAggregates.fromJson(m('neighbourAggregates')!),
      durable: m('durable') == null ? null : DurableReport.fromJson(m('durable')!),
      router: m('router') == null ? null : RouterReport.fromJson(m('router')!),
      planeD: m('planeD') == null ? null : PlaneDReport.fromJson(m('planeD')!),
    );
  }

  /// §25.10: the ONE serialization point of the metrics the diagnostic
  /// snapshots `LogReport`, `ContactIssueReport` and `CrashReport` carry.
  ///
  /// Only anonymous delivery-layer values (§25.1): no address, no port, no
  /// neighbour row, no contact — and the cover share only as its tier
  /// (§25.5: an exact figure would travel into bug reports). The user sees
  /// the content in the preview before anything is sent (§16.7).
  Map<String, dynamic> reportMetrics({String? readiness, int? answering}) => {
        'readiness': ?readiness,
        'answering': ?answering,
        'uptimeSeconds': uptime.inSeconds,
        if (timeInState != null) 'stateSeconds': timeInState!.inSeconds,
        if (settlingTime != null) 'settlingSeconds': settlingTime!.inSeconds,
        if (latencyMedian != null) 'latencyMedianMs': latencyMedian!.inMilliseconds,
        'latencyCount': latencyCount,
        if (families != null) 'families': families!.toJson(),
        if (connectionType != null) 'connectionType': connectionType,
        if (cover?.tier != null) 'coverTier': cover!.tier,
        'transmissionsSent': transmissionsSent,
        'transmissionsReceived': transmissionsReceived,
        'packetsSent': packetsSent,
        'packetsReceived': packetsReceived,
        // Whole MB rounded down, never the exact figure: with the packets
        // sent it would give the exact cover share in the preview (§25.5,
        // S462 E-3 "F6 a").
        'standingTodayMb': standingWholeMb(standingToday),
        if (standingBound != null) 'standingBound': standingBound,
        'refused': refused,
        'bulkEvicted': bulkEvicted,
        'postBoxEvicted': postBoxEvicted,
        if (durable != null) 'verification': durable!.verification,
        if (planeD?.natKind != null) 'natKind': planeD!.natKind,
      };
}

/// One answering neighbour, as §25.7 lists it: its address families, whether
/// it is fixed, when it last answered.
///
/// **No address, no node identifier, no contact** — §25.7 "must not be added",
/// also not for a fixed neighbour that is a contact's device (§5.2).
///
class NeighbourRow {
  /// `IPv4` / `IPv6`: the families it answered under in this run.
  final List<String> families;
  final bool fixed;
  final DateTime lastConfirmed;

  /// §25.7 "Found by": a name of mycelium's `NeighbourSource`, or `null` when
  /// §25.7 lists no source for it (cover entry, packet source).
  final String? foundBy;

  const NeighbourRow({
    required this.families,
    required this.fixed,
    required this.lastConfirmed,
    this.foundBy,
  });

  Map<String, dynamic> toJson() => {
        'families': families,
        'fixed': fixed,
        'lastConfirmed': lastConfirmed.millisecondsSinceEpoch,
        if (foundBy != null) 'foundBy': foundBy,
      };

  static NeighbourRow fromJson(Map<String, dynamic> json) => NeighbourRow(
        families: [
          for (final f in json['families'] as List<dynamic>? ?? const [])
            f as String,
        ],
        fixed: json['fixed'] as bool? ?? false,
        lastConfirmed: DateTime.fromMillisecondsSinceEpoch(
            json['lastConfirmed'] as int? ?? 0),
        foundBy: json['foundBy'] as String?,
      );
}

/// What the own router answered at this edge, and what the NAT assistant
/// needs from it — §25.9 "UPnP/PCP status, router info" (S447 B-2, B-5, B-7).
///
/// Read off the host's router mapping and interfaces when someone looks; no
/// packet of its own (§25.10). New JSON key `router`: the retired keys
/// `upnpStatus`/`pcpStatus`/`upnpRouterInfo` ([kRetiredStatsJsonKeys]) are
/// not reused.
class RouterReport {
  /// Per family, one of [kRouterAnswerStates].
  final String ipv4;
  final String ipv6;

  /// The IPv4 side is evidenced behind CGNAT/DS-Lite
  /// (`carrierSharedIpv4Evidenced`).
  final bool carrierNat;

  /// The own IPv4 address in the router's network (`routerFacingIpv4`).
  final String? lanIpv4;

  /// Manufacturer/model from the UPnP device description already read
  /// (shape of `UpnpRouterInfo.toJson`), `null` if none was read.
  final Map<String, String>? routerInfo;

  const RouterReport({
    this.ipv4 = kRouterNotAsked,
    this.ipv6 = kRouterNotAsked,
    this.carrierNat = false,
    this.lanIpv4,
    this.routerInfo,
  });

  /// The router refused for at least one family.
  bool get refused => ipv4 == kRouterRefused || ipv6 == kRouterRefused;

  /// The router granted for at least one family.
  bool get granted => ipv4 == kRouterGranted || ipv6 == kRouterGranted;

  Map<String, dynamic> toJson() => {
        'ipv4': ipv4,
        'ipv6': ipv6,
        'carrierNat': carrierNat,
        if (lanIpv4 != null) 'lanIpv4': lanIpv4,
        if (routerInfo != null) 'routerInfo': routerInfo,
      };

  static RouterReport fromJson(Map<String, dynamic> json) {
    String state(Object? v) =>
        kRouterAnswerStates.contains(v) ? v as String : kRouterNotAsked;
    final info = json['routerInfo'];
    return RouterReport(
      ipv4: state(json['ipv4']),
      ipv6: state(json['ipv6']),
      carrierNat: json['carrierNat'] as bool? ?? false,
      lanIpv4: json['lanIpv4'] as String?,
      routerInfo: info is Map
          ? {
              for (final e in info.entries)
                if (e.value is String) '${e.key}': e.value as String,
            }
          : null,
    );
  }
}

/// The switch "router mapping" (§12.7) is off — no router is asked.
const kRouterOff = 'off';

/// Not asked at this edge (the data port was found open, or no edge yet).
const kRouterNotAsked = 'notAsked';

/// The router granted a mapping (IPv4) or a pinhole (IPv6).
const kRouterGranted = 'granted';

/// A router answered and refused.
const kRouterRefused = 'refused';

/// No router answered (no UPnP/IGD, no NAT-PMP/PCP answer).
const kRouterNoAnswer = 'noAnswer';

/// IPv6: the router reports its IPv6 firewall off — nothing to grant.
const kRouterFirewallOff = 'firewallOff';

/// IPv6: the device has no global IPv6 address — nothing asked.
const kRouterNoIpv6 = 'noIpv6';

const kRouterAnswerStates = <String>{
  kRouterOff,
  kRouterNotAsked,
  kRouterGranted,
  kRouterRefused,
  kRouterNoAnswer,
  kRouterFirewallOff,
  kRouterNoIpv6,
};

/// The aggregates of §25.7, besides the count of answering neighbours.
class NeighbourAggregates {
  final int fixed;
  final int openSet;
  final bool keepsBoard;
  final bool externalRecordsOn;
  final bool ownRecordPublished;

  const NeighbourAggregates({
    required this.fixed,
    required this.openSet,
    required this.keepsBoard,
    required this.externalRecordsOn,
    required this.ownRecordPublished,
  });

  Map<String, dynamic> toJson() => {
        'fixed': fixed,
        'openSet': openSet,
        'keepsBoard': keepsBoard,
        'externalRecordsOn': externalRecordsOn,
        'ownRecordPublished': ownRecordPublished,
      };

  static NeighbourAggregates fromJson(Map<String, dynamic> json) =>
      NeighbourAggregates(
        fixed: json['fixed'] as int? ?? 0,
        openSet: json['openSet'] as int? ?? 0,
        keepsBoard: json['keepsBoard'] as bool? ?? false,
        externalRecordsOn: json['externalRecordsOn'] as bool? ?? false,
        ownRecordPublished: json['ownRecordPublished'] as bool? ?? false,
      );
}

/// The booked counters (§25.5, §25.6): the delivery layer counts them since
/// its start and only upward; the collector books the DIFFERENCE since the
/// last look into a lifetime total and a daily total.
abstract final class StatsCounter {
  static const bytesSent = 'bytesSent';
  static const bytesReceived = 'bytesReceived';
  static const packetsSent = 'packetsSent';
  static const packetsReceived = 'packetsReceived';
  static const transmissionsSent = 'transmissionsSent';
  static const transmissionsReceived = 'transmissionsReceived';
  static const forwarded = 'forwarded';
  static const refused = 'refused';
  static const bulkEvicted = 'bulkEvicted';
  static const postBoxEvicted = 'postBoxEvicted';
  static const postBoxExpired = 'postBoxExpired';

  /// Cover packets drawn and sent (`CoverStream.sent`).
  static const coverPackets = 'coverPackets';

  /// Keep-alive packets (`KeepAlive.sentV4 + sentV6`, §8.1).
  static const keepAlivePackets = 'keepAlivePackets';

  static const all = <String>[
    bytesSent,
    bytesReceived,
    packetsSent,
    packetsReceived,
    transmissionsSent,
    transmissionsReceived,
    forwarded,
    refused,
    bulkEvicted,
    postBoxEvicted,
    postBoxExpired,
    coverPackets,
    keepAlivePackets,
  ];
}

/// How long after process start an identity may have been created for its
/// settling time to count as measured from installation (§25.4): the setup
/// creates the identity and starts the service right after it.
const Duration kSettlingWindow = Duration(minutes: 10);

/// The store area and entry the counters persist under (§25.10, the
/// identity's encrypted store — no plaintext file in the profile).
const String kNetworkStatsArea = 'network_stats';
const String kNetworkStatsEntry = 'counters';

/// Collects the numbers of the network statistics (§25.10).
///
/// TWO KINDS OF NUMBER, TWO TREATMENTS:
///
/// * **Booked** ([StatsCounter]): the delivery layer counts since its start;
///   the collector keeps a lifetime and a daily total and gets the
///   DIFFERENCE to the last look ([book]). A restart of the layer resets
///   its counters to 0 — the new absolute value then counts as increment
///   (the bytes before it are booked already).
/// * **States** (neighbours, holdings, router, durable class, …): read when
///   someone looks and handed out unchanged (`note…`).
///
/// The readiness history, the settling time and the latencies are EVENTS,
/// fed at the place of the action ([noteReadiness], [noteDeliveryLatency]).
///
/// Persisted across restarts ([toPersisted], [restore]) — the booked
/// totals, the daily totals with their day, the chat counters, the history,
/// the latencies and the first `ready`. No clock here; the service writes.
class NetworkStatsCollector {
  DateTime? _startTime;
  DateTime? _installedAt;
  final Map<String, int> _total = {};
  final Map<String, int> _today = {};
  final Map<String, int> _last = {};
  DateTime? _day;
  int _messagesSent = 0;
  int _messagesReceived = 0;

  String? _state;
  DateTime? _stateSince;
  DateTime? _firstReadyAt;
  bool _settlingMeasurable = false;
  final List<HistoryPoint> _history = [];
  final List<int> _latenciesMs = [];

  /// Something changed since the last [toPersisted].
  bool dirty = false;

  /// [installedAt]: when the identity was created (§25.4 settling time).
  void markStarted({DateTime? installedAt, DateTime? now}) {
    _startTime = now ?? DateTime.now();
    _installedAt = installedAt;
    _day ??= _startTime;
  }

  Duration get uptime =>
      _startTime != null ? DateTime.now().difference(_startTime!) : Duration.zero;

  void addMessageSent() {
    _messagesSent++;
    dirty = true;
  }

  void addMessageReceived() {
    _messagesReceived++;
    dirty = true;
  }

  /// Books the delivery layer's running total [nodeTotal] of [counter].
  void book(String counter, int nodeTotal, {DateTime? now}) {
    _checkDay(now ?? DateTime.now());
    final before = _last[counter] ?? 0;
    final growth = nodeTotal >= before ? nodeTotal - before : nodeTotal;
    _last[counter] = nodeTotal;
    if (growth == 0) return;
    _total[counter] = (_total[counter] ?? 0) + growth;
    _today[counter] = (_today[counter] ?? 0) + growth;
    dirty = true;
  }

  int total(String counter) => _total[counter] ?? 0;
  int today(String counter) => _today[counter] ?? 0;

  /// The readiness state machine reported [state] with [answering]
  /// neighbours (§22.7) — every change of state OR number (`mycelium_seam`).
  void noteReadiness(String state, int answering, {DateTime? now}) {
    final t = now ?? DateTime.now();
    if (state != _state) {
      _state = state;
      _stateSince = t;
    }
    if (state == kStatsReady && _firstReadyAt == null && _settlingMeasurable) {
      _firstReadyAt = t;
    }
    final last = _history.isEmpty ? null : _history.last;
    if (last == null || last.state != state || last.answering != answering) {
      _history.add(HistoryPoint(t, state, answering));
      while (_history.length > kHistoryEntries) {
        _history.removeAt(0);
      }
    }
    dirty = true;
  }

  /// One own send went from `in transit` to `delivered` after [d] (§9).
  /// `false`: not taken (a negative span — the clock went back).
  bool noteDeliveryLatency(Duration d) {
    if (d.isNegative) return false;
    _latenciesMs.add(d.inMilliseconds);
    while (_latenciesMs.length > kLatencySamples) {
      _latenciesMs.removeAt(0);
    }
    dirty = true;
    return true;
  }

  /// The median and count [collect] reports, for the measurement line of
  /// every sample (S462, M-C).
  int? get latencyMedianMs => _median(_latenciesMs);
  int get latencyCount => _latenciesMs.length;

  /// The day [_checkDay] closed last and nobody has taken yet — for the
  /// one measurement line per day (S462: G-1 a, G-2 b).
  StatsClosedDay? _closedDay;

  /// Hands out the closed day once.
  StatsClosedDay? takeClosedDay() {
    final d = _closedDay;
    _closedDay = null;
    return d;
  }

  // ── States, read when someone looks ─────────────────────────────────
  AddressFamilies? _families;
  String? _connectionType;
  CoverReport? _coverState; // tier filled in [collect]
  int? _standingBound;
  int? _postBoxHeld;
  int _postBoxBound = 0;
  int? _bulkUsed;
  int _bulkBudget = 0;
  int _parkedLost = 0;
  bool _layer = false;
  List<NeighbourRow> _neighbours = const [];
  NeighbourAggregates? _neighbourAggregates;
  DurableReport? _durable;
  RouterReport? _router;
  PlaneDReport? _planeD;

  void noteFamilies(AddressFamilies? f) => _families = f;
  void noteConnectionType(String? t) => _connectionType = t;

  /// The cover stream's rate now; the tier is measured in [collect].
  void noteCover({
    required int meanSeconds,
    required bool metered,
    required bool emptyReduced,
  }) {
    _layer = true;
    _coverState = CoverReport(
        tier: null,
        meanSeconds: meanSeconds,
        metered: metered,
        emptyReduced: emptyReduced);
  }

  void noteStandingBound(int? bytesPerDay) => _standingBound = bytesPerDay;

  void notePostBox({required int held, required int bound}) {
    _postBoxHeld = held;
    _postBoxBound = bound;
  }

  void noteBulk({required int used, required int budget}) {
    _bulkUsed = used;
    _bulkBudget = budget;
  }

  void noteParkedLost(int lost) => _parkedLost = lost;

  /// §25.7: empty without a host — a remembered neighbour is no answering
  /// one (§22.7.1).
  void noteNeighbours(List<NeighbourRow> rows, NeighbourAggregates? aggregates) {
    _neighbours = rows;
    _neighbourAggregates = aggregates;
  }

  /// The rows of the last look — the answering neighbours per family of
  /// §25.4 are counted from the same rows, so the two cannot disagree.
  List<NeighbourRow> get neighbours => _neighbours;

  void noteDurable(DurableReport? d) => _durable = d;
  void noteRouter(RouterReport? report) => _router = report;
  void notePlaneD(PlaneDReport? d) => _planeD = d;

  /// Standing traffic today (§5.6; S461 E-21 G-1 a): cover stream +
  /// keep-alive, every packet [kWirePacketBytes].
  int get _standingToday =>
      (today(StatsCounter.coverPackets) + today(StatsCounter.keepAlivePackets)) *
      kWirePacketBytes;

  /// Resets the daily totals when the calendar date changed; the day that
  /// ends is kept for [takeClosedDay] when it counted anything.
  void _checkDay(DateTime now) {
    final d = _day;
    if (d == null || now.day != d.day || now.month != d.month || now.year != d.year) {
      if (d != null && _today.isNotEmpty) {
        _closedDay = StatsClosedDay(
          day: d,
          standing: _standingToday,
          bound: _layer ? _standingBound : null,
          coverTier: CoverReport.tierOf(today(StatsCounter.coverPackets),
              today(StatsCounter.packetsSent)),
        );
      }
      _today.clear();
      _day = now;
      dirty = true;
    }
  }

  static int? _median(List<int> values) {
    if (values.isEmpty) return null;
    final s = [...values]..sort();
    final mid = s.length ~/ 2;
    return s.length.isOdd ? s[mid] : (s[mid - 1] + s[mid]) ~/ 2;
  }

  /// Builds the snapshot for the network statistics.
  NetworkStats collect({required bool isRunning, String? profileDir, DateTime? now}) {
    final t = now ?? DateTime.now();
    _checkDay(t);
    final median = _median(_latenciesMs);
    final first = _firstReadyAt, installed = _installedAt;
    final c = _coverState;
    return NetworkStats(
      uptime: _startTime != null ? t.difference(_startTime!) : Duration.zero,
      isRunning: isRunning,
      timeInState: _stateSince == null ? null : t.difference(_stateSince!),
      settlingTime: first == null || installed == null
          ? null
          : (first.isBefore(installed) ? Duration.zero : first.difference(installed)),
      settlingMeasurable: _settlingMeasurable,
      latencyMedian: median == null ? null : Duration(milliseconds: median),
      latencyCount: _latenciesMs.length,
      families: _families,
      connectionType: _connectionType,
      history: List.unmodifiable(_history),
      bytesSentTotal: total(StatsCounter.bytesSent),
      bytesReceivedTotal: total(StatsCounter.bytesReceived),
      bytesSentToday: today(StatsCounter.bytesSent),
      bytesReceivedToday: today(StatsCounter.bytesReceived),
      packetsSent: total(StatsCounter.packetsSent),
      packetsReceived: total(StatsCounter.packetsReceived),
      transmissionsSent: total(StatsCounter.transmissionsSent),
      transmissionsReceived: total(StatsCounter.transmissionsReceived),
      messagesSent: _messagesSent,
      messagesReceived: _messagesReceived,
      cover: c == null
          ? null
          : CoverReport(
              tier: CoverReport.tierOf(today(StatsCounter.coverPackets),
                  today(StatsCounter.packetsSent)),
              meanSeconds: c.meanSeconds,
              metered: c.metered,
              emptyReduced: c.emptyReduced),
      standingToday: _standingToday,
      standingBound: _layer ? _standingBound : null,
      coverPacketsToday: today(StatsCounter.coverPackets),
      packetsSentToday: today(StatsCounter.packetsSent),
      postBoxHeld: _postBoxHeld,
      postBoxBound: _postBoxBound,
      bulkUsed: _bulkUsed,
      bulkBudget: _bulkBudget,
      forwarded: total(StatsCounter.forwarded),
      refused: total(StatsCounter.refused),
      bulkEvicted: total(StatsCounter.bulkEvicted),
      postBoxEvicted: total(StatsCounter.postBoxEvicted),
      postBoxExpired: total(StatsCounter.postBoxExpired),
      parkedLost: _parkedLost,
      profileDataBytes: measureProfileData(profileDir),
      layerCounters: _layer,
      neighbours: _neighbours,
      neighbourAggregates: _neighbourAggregates,
      durable: _durable,
      router: _router,
      planeD: _planeD,
    );
  }

  // ── Persistence (§25.10 "the counters are written to disk") ────────

  Map<String, dynamic> toPersisted() {
    dirty = false;
    return {
      'total': Map<String, int>.from(_total),
      'today': Map<String, int>.from(_today),
      if (_day != null) 'day': _day!.millisecondsSinceEpoch,
      'messagesSent': _messagesSent,
      'messagesReceived': _messagesReceived,
      // Microseconds, as the identity's createdAt (ISO-8601) keeps them:
      // in milliseconds the settling time changed by up to 1 ms across a
      // restart (and became 0 when ready came within 1 ms of creation).
      if (_firstReadyAt != null) 'firstReadyAtUs': _firstReadyAt!.microsecondsSinceEpoch,
      'settlingMeasurable': _settlingMeasurable,
      'history': [for (final h in _history) h.toJson()],
      'latenciesMs': List<int>.from(_latenciesMs),
    };
  }

  /// Takes over what [toPersisted] wrote — after [markStarted]. [saved]
  /// `null`: the identity had no record yet; its settling time is
  /// measurable only if it was created within [kSettlingWindow] before this
  /// start (otherwise it predates the counter — no claim, §25.2 rule 4).
  void restore(Map<String, dynamic>? saved) {
    if (saved == null) {
      final installed = _installedAt, start = _startTime;
      _settlingMeasurable = installed != null &&
          start != null &&
          installed.isAfter(start.subtract(kSettlingWindow));
      dirty = true;
      return;
    }
    Map<String, int> counts(Object? j) => {
          if (j is Map)
            for (final e in j.entries)
              if (e.value is num) '${e.key}': (e.value as num).toInt(),
        };
    _total
      ..clear()
      ..addAll(counts(saved['total']));
    _today
      ..clear()
      ..addAll(counts(saved['today']));
    final day = saved['day'];
    _day = day is num ? DateTime.fromMillisecondsSinceEpoch(day.toInt()) : _day;
    _messagesSent = (saved['messagesSent'] as num?)?.toInt() ?? 0;
    _messagesReceived = (saved['messagesReceived'] as num?)?.toInt() ?? 0;
    final f = saved['firstReadyAtUs'];
    _firstReadyAt = f is num ? DateTime.fromMicrosecondsSinceEpoch(f.toInt()) : null;
    _settlingMeasurable = saved['settlingMeasurable'] as bool? ?? false;
    _history
      ..clear()
      ..addAll([
        for (final h in saved['history'] as List<dynamic>? ?? const [])
          ?HistoryPoint.fromJson(h),
      ]);
    while (_history.length > kHistoryEntries) {
      _history.removeAt(0);
    }
    _latenciesMs
      ..clear()
      ..addAll([
        for (final v in saved['latenciesMs'] as List<dynamic>? ?? const [])
          if (v is num) v.toInt(),
      ]);
    _checkDay(DateTime.now());
  }

  /// §25.3 "Profile data on disk": the identity's store (`messages.db` with
  /// its journals) and the delivery layer's files under the profile
  /// (`mycelium/`); attachments are not counted.
  static int measureProfileData(String? profileDir) {
    if (profileDir == null) return 0;
    var total = 0;
    try {
      for (final name in const [
        'messages.db',
        'messages.db-wal',
        'messages.db-shm',
        'messages.db-journal',
      ]) {
        final f = File('$profileDir/$name');
        if (f.existsSync()) total += f.lengthSync();
      }
      final layer = Directory('$profileDir/mycelium');
      if (layer.existsSync()) {
        for (final e in layer.listSync(recursive: true, followLinks: false)) {
          if (e is File) total += e.lengthSync();
        }
      }
    } on FileSystemException {
      // A file vanished between listing and measuring: the sum so far.
    }
    return total;
  }
}

/// §25.5 "Quota utilization" (S461 E-21 G-1 a): the budget line of v4_2
/// §5.6 for the current situation, in bytes per day — the cover stream at
/// its mean [coverMean] (`R_cover` 8 s → 12.96 MB, `R_metered` 60 s →
/// 1.73 MB) plus one keep-alive path per entry of [keepAlive] at its
/// interval (IPv4 30 s → 3.46 MB, IPv6 60 s → 1.73 MB). Every packet is
/// [kWirePacketBytes]. With empty packets reduced (§12.7) the cover stream
/// sends at most this, so the same line stays its upper bound.
int standingBoundPerDay(
    {required Duration coverMean, Iterable<Duration> keepAlive = const []}) {
  int perDay(Duration d) => d.inMilliseconds <= 0
      ? 0
      : (Duration.millisecondsPerDay ~/ d.inMilliseconds) * kWirePacketBytes;
  return perDay(coverMean) + keepAlive.fold<int>(0, (a, d) => a + perDay(d));
}

/// The readiness state names of `mycelium`'s `ReadinessState` as the seam
/// reports them (`ReadinessState.name`).
const kStatsReady = 'ready';
