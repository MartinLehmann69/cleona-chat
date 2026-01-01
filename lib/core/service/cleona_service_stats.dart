part of 'cleona_service.dart';

// The network statistics at the service (v4_2 §25.10): booking the delivery
// layer's counters, reading its states, persisting the counters.
//
// ── NO TRAFFIC ─────────────────────────────────────────────────────────
// Everything here READS what the node counts anyway (wire, splitter,
// forwarder, cover stream, keep-alive, holders, readiness) — no packet, no
// question to another node (§25.10 "the dashboard generates zero network
// traffic"). The one clock is local: the counters are written to the
// identity's encrypted store every [kStatsSaveEvery] and at the stop
// (§25.10 "written to disk periodically"); it touches no socket.

/// How often the booked counters are written (§25.10).
const Duration kStatsSaveEvery = Duration(minutes: 5);

final Expando<Timer> _statsSaveClock = Expando<Timer>('network-stats-save');

extension CleonaServiceStats on CleonaService {
  /// At the service's start: the uptime clock, the identity's settling
  /// window and the counters from the last run.
  void statsStart() {
    statsCollector.markStarted(installedAt: identity.createdAt);
    Map<String, dynamic>? saved;
    try {
      saved = store.entry(kNetworkStatsArea, kNetworkStatsEntry);
    } on Object catch (e) {
      _log.warn('network statistics: counters not read: $e');
    }
    statsCollector.restore(saved);
    _statsLogClosedDay(); // a record of an earlier day closes it here
    _statsSaveClock[this]?.cancel();
    _statsSaveClock[this] = Timer.periodic(kStatsSaveEvery, (_) {
      statsBook();
      statsSave();
    });
  }

  /// At the stop: book the last numbers, write them, end the clock.
  void statsStop() {
    _statsSaveClock[this]?.cancel();
    _statsSaveClock[this] = null;
    try {
      statsBook();
    } on Object catch (e) {
      _log.warn('network statistics: last booking failed: $e');
    }
    statsSave();
  }

  /// Writes the counters when something changed since the last write.
  void statsSave() {
    if (!statsCollector.dirty) return;
    try {
      store.putEntry(
          kNetworkStatsArea, kNetworkStatsEntry, statsCollector.toPersisted());
    } on Object catch (e) {
      _log.warn('network statistics: counters not written: $e');
    }
  }

  /// §25.4 "Delivery latency" (`in transit` → `delivered`): an own send
  /// became `delivered` now, and [inTransitSince] is the moment it became
  /// `in transit` (§9.1): the `sentAt` of the display message before the
  /// change, handed out once by `UiMessage.takeDeliveredFrom` (the status
  /// setter notes it at the first `delivered`; `sentAt` is stored with the
  /// message, so it outlives a restart). For a group message it is the
  /// moment the message as a whole became `in transit`, and the sample comes
  /// when the last leg is receipted (`UiMessage.isFullyDelivered`). The only
  /// caller is `persistMessage`. `null` — the moment is not known — gives
  /// no sample: the latency is never counted from another moment (the send,
  /// the placing).
  ///
  /// Measurement line (S462, M-C — latency across platforms, foreground
  /// and background): one line per sample with the span, the median and
  /// the count the view shows. No message identifier, no contact.
  void statsDelivered(DateTime? inTransitSince) {
    if (inTransitSince == null) return;
    final c = statsCollector;
    final span = DateTime.now().difference(inTransitSince);
    if (!c.noteDeliveryLatency(span)) {
      _log.info('network statistics: delivery latency not taken — '
          'negative span ${span.inMilliseconds} ms (clock went back)');
      return;
    }
    _log.info('network statistics: delivery latency ${span.inMilliseconds} ms '
        '(in transit -> delivered), median ${c.latencyMedianMs} ms over '
        '${c.latencyCount} sends');
  }

  /// The measurement line of a closed day (S462: G-1 a, G-2 b), once.
  void _statsLogClosedDay() {
    final d = statsCollector.takeClosedDay();
    if (d != null) _log.info(d.logLine);
  }

  /// Books the delivery layer's counters and reads its states (§25.10).
  void statsBook() {
    final c = statsCollector;
    final host = myceliumMailbox?.host;
    final node = host?.node;
    if (host != null && node != null) {
      final w = node.wireCounters;
      c.book(StatsCounter.bytesSent, w.bytesSent);
      c.book(StatsCounter.bytesReceived, w.bytesReceived);
      c.book(StatsCounter.packetsSent, w.packetsSent);
      c.book(StatsCounter.packetsReceived, w.packetsReceived);
      c.book(StatsCounter.transmissionsSent, node.transmissionsSent);
      c.book(StatsCounter.transmissionsReceived, node.transmissionsReceived);
      // §25.6 "Forwarded": transmissions handed on under step 3 — a `0x20`
      // to a registered device, a `0x22` to at least one next hop.
      final f = node.forwarder;
      c.book(StatsCounter.forwarded, f.passed + f.detoursHanded);
      c.book(StatsCounter.refused, f.refused);
      c.book(StatsCounter.bulkEvicted, host.bulk.holder.evicted);
      // The post box holder sits behind the node's deposit without an
      // outside reader: its process totals (one host per device).
      c.book(StatsCounter.postBoxEvicted, PostBoxHolder.evictedInProcess);
      c.book(StatsCounter.postBoxExpired, PostBoxHolder.expiredInProcess);
      final cover = node.coverStream;
      c.book(StatsCounter.coverPackets, cover.sent);
      final keep = host.network.keepAlive;
      c.book(StatsCounter.keepAlivePackets, keep.sentV4 + keep.sentV6);
      c.noteCover(
          meanSeconds: cover.mean.inSeconds,
          metered: cover.metered,
          emptyReduced: cover.reduced);
      c.noteStandingBound(standingBoundPerDay(
          coverMean: cover.mean, keepAlive: _statsKeepAlivePaths(keep)));
      c.notePostBox(held: node.postBoxDeposit.held, bound: kAtMostProValue);
      c.noteBulk(
          used: host.bulk.holder.usedBytes, budget: host.bulk.holder.budget);
    }
    _statsNeighbours();
    final rows = c.neighbours;
    c.noteFamilies(node == null
        ? null
        : AddressFamilies(
            socket4: node.speaks(InternetAddress.loopbackIPv4),
            socket6: node.speaks(InternetAddress.loopbackIPv6),
            answering4: rows.where((r) => r.families.contains('IPv4')).length,
            answering6: rows.where((r) => r.families.contains('IPv6')).length,
          ));
    c.noteConnectionType(NetworkKind.instance.connectionType);
    c.noteParkedLost(_statsParkedLost());
    final router = _statsRouter();
    c.noteRouter(router);
    c.notePlaneD(_statsPlaneD(router));
    c.noteDurable(_statsDurable());
    _statsLogClosedDay();
  }

  /// The keep-alive paths running now (§8.1): IPv4 to one neighbour unless
  /// it rests, IPv6 to each target — each at its interval.
  List<Duration> _statsKeepAlivePaths(KeepAlive keep) {
    final now = DateTime.now();
    return [
      if (!keep.v4Rests(now) &&
          keep.targetFor(InternetAddressType.IPv4, now) != null)
        keep.intervalV4,
      for (final _ in keep.targetsV6(now)) keep.intervalV6,
    ];
  }

  /// §25.9 — NAT kind, public address, callability, D-sessions; from
  /// evidence only (§25.2 rule 4).
  PlaneDReport? _statsPlaneD(RouterReport? router) {
    final host = myceliumMailbox?.host;
    if (host == null) return null;
    final net = host.network;
    final keep = net.keepAlive;
    final now = DateTime.now();
    final open = keep.familyOpen(InternetAddressType.IPv4) ||
        keep.familyOpen(InternetAddressType.IPv6);
    final mapped = router?.granted ?? false;
    final translated = keep.targetFor(InternetAddressType.IPv4, now) != null ||
        keep.targetsV6(now).isNotEmpty;
    final natKind = open
        ? kNatOpen
        : mapped
            ? kNatMapped
            : (router?.carrierNat ?? false)
                ? kNatCarrier
                : translated
                    ? kNatTranslated
                    : null;
    final outside = net.ownMapped ?? net.ownMirrored;
    // §22.5.2: inbound reachability is evidenced by an open family, a
    // granted mapping or a packet that arrived unasked (`syncPartnersInbound`).
    final callable = open || mapped || (syncPartnersInbound ?? 0) > 0;
    final starts = <DateTime>[
      if (callManager.inCall) callManager.currentCall!.startedAt,
      if (currentGroupCall case final g?
          when g.state != GroupCallState.idle && g.state != GroupCallState.ended)
        g.startedAt,
    ];
    final oldest = starts.isEmpty
        ? null
        : starts.reduce((a, b) => a.isBefore(b) ? a : b);
    return PlaneDReport(
      natKind: natKind,
      publicAddress: outside?.address.address,
      publicPort: outside?.port,
      callable: callable,
      sessions: starts.length,
      longestSession: oldest == null ? null : now.difference(oldest),
    );
  }

  /// §25.8 — the durable-object class (moderation channel) from the
  /// device's hub; `null` without the moderation channel.
  DurableReport? _statsDurable() {
    final hub = systemChannelHub;
    final m = hub.moderation;
    if (m == null) return null;
    final today =
        DateTime.now().toUtc().millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
    DurableBudget part(ModerationBudget b) {
      final s = m.budgetState(b);
      final newest = s.newestHeldDay;
      return DurableBudget(
          bytes: s.bytes,
          limit: s.limit,
          trimmed: s.trimmed,
          newestHeldAgeDays: newest == null ? null : (today - newest).clamp(0, 1 << 30));
    }

    final parts = {for (final b in ModerationBudget.values) b: part(b)};
    final SystemObjectStore objects = hub.store;
    final t = hub.transport;
    final v = t is DurableNode ? t.questions.verification : null;
    final state = v?.stateOf(kChannelModeration) ?? DurableVerificationState.unknown;
    return DurableReport(
      phone: Platform.isAndroid || Platform.isIOS,
      totalBytes: parts.values.fold(0, (a, p) => a + p.bytes),
      totalLimit: parts.values.fold(0, (a, p) => a + p.limit),
      directory: parts[ModerationBudget.directory]!,
      deadline: parts[ModerationBudget.deadline]!,
      rolling: parts[ModerationBudget.rolling]!,
      byKind: {
        kDurableKindDirectory: m.heldOf(ModerationKind.directoryEntry).length,
        kDurableKindRegistration: m.heldOf(ModerationKind.registration).length,
        kDurableKindCase: m.heldOf(ModerationKind.caseFile).length,
        kDurableKindVote: m.heldOf(ModerationKind.vote).length,
        kDurableKindTombstone: m.heldOf(ModerationKind.tombstone).length,
        kDurableKindCsam: m.heldOf(ModerationKind.csam).length,
        kDurableKindCrash: objects.fingerprintCount,
        kDurableKindFeature: objects.reports(kChannelFeatureRequests).length,
      },
      index: [
        for (final ch in [kChannelBugLog, kChannelFeatureRequests])
          DurableClassIndex(ch, hub.stock.held(ch).length, objects.bytesIn(ch)),
        DurableClassIndex(kChannelModeration, hub.stock.held(kChannelModeration).length,
            parts.values.fold<int>(0, (a, p) => a + p.bytes)),
        if (hub.recovery != null)
          DurableClassIndex(kChannelRecovery, hub.stock.held(kChannelRecovery).length, null),
      ],
      held: m.heldCount,
      notHeld: m.notHeldCount,
      sameAnswers: v?.sameAt(kChannelModeration),
      differentAnswers: v?.differentAt(kChannelModeration),
      verification: switch (state) {
        DurableVerificationState.complete => kVerificationComplete,
        DurableVerificationState.diverging => kVerificationDiverging,
        DurableVerificationState.unknown => kVerificationUnknown,
      },
    );
  }
}
