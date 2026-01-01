import 'dart:async';
import 'package:flutter/material.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/ipc/ipc_client.dart';
import 'package:cleona/core/stats/network_stats.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/util/uplink_state.dart'
    show kConnectionCellular, kConnectionEthernet, kConnectionVpn, kConnectionWlan;
import 'package:cleona/ui/components/connection_sheet.dart';
import 'package:cleona/ui/components/readiness_history_chart.dart';

/// The network statistics — v4_2 Chapter 25, one section per paragraph:
///
///   1. Readiness and delivery layer (§25.4) — with the history
///   2. Own traffic (§25.5)
///   3. Contribution (§25.6)
///   4. Neighbours (§25.7)
///   5. Durable-object class (§25.8)
///   6. Plane D, separate and labeled (§25.9)
///
/// ── WHAT FELL WITH S461 ─────────────────────────────────────────────
///
/// The tiles of the replaced V4.1 layer (entry records, slots, assembler,
/// control queue, blind placements) and the "relay" tiles without a writer
/// under mycelium (B-1). A group without a source on this device is not
/// shown (§25.2 rule 4: "show nothing that is not substantiated").
///
/// Callers wrap it in `SafeArea(top: false, …)` (work rule 6):
/// `home_screen.dart`, `settings_screen.dart`, `main.dart`.
class NetworkStatsScreen extends StatefulWidget {
  final ICleonaService service;
  const NetworkStatsScreen({super.key, required this.service});

  @override
  State<NetworkStatsScreen> createState() => _NetworkStatsScreenState();
}

class _NetworkStatsScreenState extends State<NetworkStatsScreen> {
  NetworkStats _stats = const NetworkStats();

  /// §22.7 — read along at the 5-s cadence; it stands directly on the
  /// service interface (`ICleonaService.readinessState`).
  String _readiness = kReadinessSearching;
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    _refresh();
    // §25: the page updates itself every 5 s — a local read, no traffic.
    _refreshTimer = Timer.periodic(const Duration(seconds: 5), (_) => _refresh());
  }

  Future<void> _refresh() async {
    final service = widget.service;
    NetworkStats stats;
    if (service is IpcClient) {
      stats = await service.fetchNetworkStats();
    } else {
      stats = service.getNetworkStats();
    }
    if (mounted) {
      setState(() {
        _stats = stats;
        _readiness = service.readinessState;
      });
    }
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final cs = Theme.of(context).colorScheme;
    final s = _stats;
    // One child per section, at a fixed index: a ListView keeps the offset
    // of an INDEX, so a neighbour row added above the viewport (5-s refresh)
    // moved everything the user was reading down by one row.
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        _section(_readinessSection(locale, cs, s)),
        _section([const Divider(), ..._trafficSection(locale, cs, s)]),
        _section([const Divider(), ..._contributionSection(locale, cs, s)]),
        _section([
          if (s.neighbourAggregates != null) ...[
            const Divider(),
            ..._neighbourSection(locale, s),
          ],
        ]),
        _section([
          if (s.durable case final d?) ...[
            const Divider(),
            ..._durableSection(locale, cs, d),
          ],
        ]),
        _section([const Divider(), _planeDSection(locale, cs, s)]),
        const SizedBox(height: 16),
      ],
    );
  }

  Widget _section(List<Widget> children) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      );

  String _of(AppLocale l, Object x, Object y) =>
      l.tr('stats_x_of_y', {'x': '$x', 'y': '$y'});

  Widget _note(BuildContext context, String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Text(
          text,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
      );

  // ── §25.4 ───────────────────────────────────────────────────────────
  List<Widget> _readinessSection(AppLocale l, ColorScheme cs, NetworkStats s) {
    final syncPartnersInbound = widget.service.syncPartnersInbound;
    final f = s.families;
    return [
      _SectionHeader(l.get('stats_section_readiness')),
      // §25.4: the badge mirrors the readiness state 1:1 — the lead metric,
      // shown once; the hint says what is still missing (§22.7.1).
      _HealthBadge(readiness: _readiness),
      _note(
          context,
          switch (_readiness) {
            kReadinessReady => l.get('readiness_ready_hint'),
            kReadinessConnecting => l.get('readiness_connecting_hint'),
            _ => l.get('readiness_searching_hint'),
          }),
      if (s.timeInState case final t?)
        _StatTile(
          icon: Icons.hourglass_top,
          label: l.get('stats_time_in_state'),
          value: _formatDuration(t),
        ),
      // §25.4 "Answering neighbours … against the optimum of 32". The colour
      // belongs to the readiness, not to the number (§22.7.3).
      _LeadStatTile(
        icon: Icons.call_split,
        label: l.get('stats_answering_neighbours'),
        value: _of(l, widget.service.independentSyncPartners, kNeighbourOptimum),
        note: l.get('stats_answering_neighbours_note'),
        color: readinessColor(_readiness, cs),
        onTap: () => showConnectionSheet(context, widget.service),
      ),
      if (f != null && (f.socket4 || f.socket6))
        _StatTile(
          icon: Icons.lan,
          label: l.get('stats_address_families'),
          value: [
            if (f.socket4) 'IPv4: ${f.answering4}',
            if (f.socket6) 'IPv6: ${f.answering6}',
          ].join(' · '),
          note: l.get('stats_address_families_note'),
        ),
      // E-41: the inbound half — whether anyone reached this node from outside.
      if (syncPartnersInbound != null) ...[
        _StatTile(
          icon: Icons.south_west,
          label: l.get('stats_inbound_addresses'),
          value: '$syncPartnersInbound',
        ),
        // The one allowed threshold (§22.7.3): it chooses a text, no colour.
        _note(context,
            '${l.get(syncPartnersInbound > 0 ? 'reach_inbound_yes' : 'reach_inbound_no')} — ${l.get('reach_inbound_explain')}'),
        // §25.9: the assistant is opened from the inbound line (§25.4).
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 16, 8),
            child: TextButton.icon(
              key: const ValueKey('stats-open-nat-wizard'),
              icon: const Icon(Icons.router),
              label: Text(l.get('nat_wizard_open')),
              onPressed: widget.service.requestNatWizard,
            ),
          ),
        ),
      ],
      if (s.settlingMeasurable || s.settlingTime != null)
        _StatTile(
          icon: Icons.flag,
          label: l.get('stats_settling_time'),
          value: s.settlingTime == null
              ? l.get('stats_not_yet_reached')
              : _formatDuration(s.settlingTime!),
        ),
      _StatTile(
        icon: Icons.mark_email_read,
        label: l.get('stats_delivery_latency'),
        value: s.latencyMedian == null
            ? l.get('stats_no_measurement')
            : l.tr('stats_latency_value', {
                'median': _formatLatency(s.latencyMedian!),
                'count': '${s.latencyCount}',
              }),
      ),
      _StatTile(
        icon: Icons.settings_ethernet,
        label: l.get('stats_connection_type'),
        value: l.get(switch (s.connectionType) {
          kConnectionWlan => 'stats_conn_wlan',
          kConnectionEthernet => 'stats_conn_ethernet',
          kConnectionVpn => 'stats_conn_vpn',
          kConnectionCellular => 'stats_conn_cellular',
          _ => 'stats_unknown',
        }),
      ),
      // §25.4 / §24.4.2: the data-saving mode as a visible state, with its
      // consequence next to it.
      _StatTile(
        icon: Icons.data_saver_on,
        label: l.get('datasaver_title'),
        value: l.get(widget.service.dataSaverActive
            ? 'datasaver_state_on'
            : 'datasaver_state_off'),
        color: widget.service.dataSaverActive ? Colors.orange : null,
      ),
      _note(context, l.get('datasaver_consequence')),
      _StatTile(
        icon: Icons.timer,
        label: l.get('stats_uptime'),
        value: _formatDuration(s.uptime),
      ),
      // B-3: the status in 34 languages, no fixed English text.
      _StatTile(
        icon: Icons.circle,
        label: l.get('stats_status'),
        value: l.get(
            s.isRunning ? 'stats_status_running' : 'stats_status_stopped'),
        color: s.isRunning ? Colors.green : cs.error,
      ),
      _SubHeader(l.get('stats_history')),
      if (s.history.isEmpty)
        _note(context, l.get('stats_history_empty'))
      else ...[
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: ReadinessHistoryChart(
            key: const ValueKey('stats-history-chart'),
            points: s.history,
            now: DateTime.now(),
            readyColor: readinessColor(kReadinessReady, cs),
            connectingColor: readinessColor(kReadinessConnecting, cs),
            searchingColor: readinessColor(kReadinessSearching, cs),
            neighbourColor: cs.primary,
            gridColor: cs.outlineVariant,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: Wrap(spacing: 16, children: [
            _Legend(color: Colors.green, text: l.get('stats_readiness')),
            _Legend(color: cs.primary, text: l.get('stats_history_neighbours')),
          ]),
        ),
      ],
    ];
  }

  // ── §25.5 ───────────────────────────────────────────────────────────
  List<Widget> _trafficSection(AppLocale l, ColorScheme cs, NetworkStats s) {
    final cover = s.cover;
    return [
      _SectionHeader(l.get('stats_section_traffic')),
      _StatTile(
          icon: Icons.upload,
          label: l.get('stats_sent_total'),
          value: _formatBytes(s.bytesSentTotal)),
      _StatTile(
          icon: Icons.download,
          label: l.get('stats_received_total'),
          value: _formatBytes(s.bytesReceivedTotal)),
      _StatTile(
          icon: Icons.today,
          label: l.get('stats_sent_today'),
          value: _formatBytes(s.bytesSentToday)),
      _StatTile(
          icon: Icons.today,
          label: l.get('stats_received_today'),
          value: _formatBytes(s.bytesReceivedToday)),
      // §25.5: a tier, never a percentage, and labelled as protection.
      if (cover?.tier case final tier?) ...[
        _StatTile(
          icon: Icons.shield,
          label: l.get('stats_cover_share'),
          value: l.get(tier == kCoverTierHigh ? 'stats_tier_high' : 'stats_tier_reduced'),
          note: l.get('stats_cover_share_note'),
        ),
        _StatTile(
          icon: Icons.mail,
          label: l.get('stats_payload_share'),
          value: l.get(tier == kCoverTierHigh ? 'stats_tier_low' : 'stats_tier_high'),
        ),
      ],
      if (cover != null)
        _StatTile(
          icon: Icons.graphic_eq,
          label: l.get('stats_cover_rate'),
          value: l.tr(
              cover.metered ? 'stats_cover_rate_metered' : 'stats_cover_rate_wlan',
              {'s': '${cover.meanSeconds}'}),
          note: cover.emptyReduced ? l.get('stats_empty_reduced') : null,
        ),
      // §25.5 (S461 E-21 G-1 a): standing traffic against the §5.6 line of
      // the current situation — a plain figure, no bar. x in whole MB rounded
      // down (S462 E-3 "F6 a"): next to "Bytes sent (today)" an exact x would
      // give the exact cover share from a screenshot.
      if (s.standingBound case final bound?)
        _StatTile(
          icon: Icons.speed,
          label: l.get('stats_quota'),
          value: l.tr('stats_x_of_at_most_y', {
            'x': formatStandingMb(s.standingToday),
            'y': _formatBytes(bound),
          }),
          note: l.get('stats_quota_note'),
        ),
      if (s.layerCounters) ...[
        _StatTile(
            icon: Icons.outbox,
            label: l.get('stats_transmissions_sent'),
            value: '${s.transmissionsSent}'),
        _StatTile(
            icon: Icons.move_to_inbox,
            label: l.get('stats_transmissions_received'),
            value: '${s.transmissionsReceived}'),
        _StatTile(
            icon: Icons.north_east,
            label: l.get('stats_packets_sent'),
            value: '${s.packetsSent}'),
        _StatTile(
            icon: Icons.south_west,
            label: l.get('stats_packets_received'),
            value: '${s.packetsReceived}'),
      ],
      _StatTile(
          icon: Icons.message,
          label: l.get('stats_messages_sent'),
          value: '${s.messagesSent}'),
      _StatTile(
          icon: Icons.message_outlined,
          label: l.get('stats_messages_received'),
          value: '${s.messagesReceived}'),
    ];
  }

  // ── §25.6 ───────────────────────────────────────────────────────────
  List<Widget> _contributionSection(AppLocale l, ColorScheme cs, NetworkStats s) {
    return [
      _SectionHeader(l.get('stats_section_contribution')),
      if (s.postBoxHeld case final held?)
        _StatTile(
          icon: Icons.inventory_2,
          label: l.get('stats_post_box_held'),
          value: '$held',
          note: l.tr('stats_post_box_held_note', {'max': '${s.postBoxBound}'}),
        ),
      if (s.bulkUsed case final used?)
        _StatTile(
          icon: Icons.storage,
          label: l.get('stats_bulk_cache'),
          value: _of(l, _formatBytes(used), _formatBytes(s.bulkBudget)),
        ),
      if (s.layerCounters) ...[
        _StatTile(
          icon: Icons.swap_horiz,
          label: l.get('stats_forwarded'),
          value: '${s.forwarded}',
          note: l.get('stats_forwarded_note'),
        ),
        _StatTile(
          icon: Icons.block,
          label: l.get('stats_refused'),
          value: '${s.refused}',
          color: s.refused > 0 ? Colors.orange : null,
          note: l.get('stats_capacity_signal'),
        ),
        // §25.6 / S461 E-20 G-3 b: three numbers.
        _StatTile(
          icon: Icons.remove_circle_outline,
          label: l.get('stats_bulk_evicted'),
          value: '${s.bulkEvicted}',
          color: s.bulkEvicted > 0 ? Colors.orange : null,
          note: l.get('stats_capacity_signal'),
        ),
        _StatTile(
          icon: Icons.remove_circle_outline,
          label: l.get('stats_post_box_evicted'),
          value: '${s.postBoxEvicted}',
          color: s.postBoxEvicted > 0 ? Colors.orange : null,
          note: l.get('stats_capacity_signal'),
        ),
        _StatTile(
          icon: Icons.event_busy,
          label: l.get('stats_post_box_expired'),
          value: '${s.postBoxExpired}',
          note: l.get('stats_normal_operation'),
        ),
      ],
      _StatTile(
        icon: Icons.dataset,
        label: l.get('stats_profile_data'),
        value: _formatBytes(s.profileDataBytes),
      ),
    ];
  }

  // ── §25.7 ───────────────────────────────────────────────────────────
  List<Widget> _neighbourSection(AppLocale l, NetworkStats s) {
    final a = s.neighbourAggregates!;
    return [
      // "Answering neighbours against the optimum of 32" stands once, in
      // the lead tile of §25.4 — one number per statement.
      _SectionHeader(l.get('settings_neighbours')),
      _StatTile(
          icon: Icons.push_pin,
          label: l.get('stats_fixed_neighbours'),
          value: '${a.fixed}'),
      _StatTile(
          icon: Icons.casino,
          label: l.get('stats_open_set'),
          value: '${a.openSet}'),
      _StatTile(
        icon: Icons.dashboard,
        label: l.get('stats_keeps_board'),
        value: l.get(a.keepsBoard ? 'invite_cell_yes' : 'invite_cell_no'),
      ),
      _StatTile(
        icon: Icons.public,
        label: l.get('external_records_title'),
        value: l.get(
            a.externalRecordsOn ? 'datasaver_state_on' : 'datasaver_state_off'),
      ),
      if (a.externalRecordsOn)
        _StatTile(
          icon: Icons.publish,
          label: l.get('stats_own_record'),
          value: l.get(a.ownRecordPublished ? 'invite_cell_yes' : 'invite_cell_no'),
        ),
      ...s.neighbours.map((n) => NeighbourRowTile(row: n)),
    ];
  }

  // ── §25.8 ───────────────────────────────────────────────────────────
  List<Widget> _durableSection(AppLocale l, ColorScheme cs, DurableReport d) {
    Widget budget(String key, DurableBudget b) => _BudgetTile(
          label: l.get(key),
          value: _of(l, _formatBytes(b.bytes), _formatBytes(b.limit)),
          fraction: b.limit <= 0 ? 0 : b.bytes / b.limit,
          // §25.8 "Overflow display (normative)": trimmed?, how many, and
          // the age of the newest object still held.
          note: b.trimmed == 0
              ? l.get('stats_not_trimmed')
              : b.newestHeldAgeDays == null
                  ? l.tr('stats_trimmed_none_held', {'n': '${b.trimmed}'})
                  : l.tr('stats_trimmed', {
                      'n': '${b.trimmed}',
                      'days': '${b.newestHeldAgeDays}',
                    }),
          warn: b.trimmed > 0,
        );
    final verification = switch (d.verification) {
      kVerificationComplete => 'stats_verification_complete',
      kVerificationDiverging => 'stats_verification_diverging',
      _ => 'stats_verification_unknown',
    };
    final classState = d.sameAnswers == null && d.differentAnswers == null
        ? l.get('stats_class_state_none')
        : l.tr('stats_class_state_value', {
            'same': '${d.sameAnswers ?? 0}',
            'different': '${d.differentAnswers ?? 0}',
          });
    String kindKey(String k) => switch (k) {
          kDurableKindDirectory => 'stats_kind_directory',
          kDurableKindRegistration => 'stats_kind_registration',
          kDurableKindCase => 'stats_kind_case',
          kDurableKindVote => 'stats_kind_vote',
          kDurableKindTombstone => 'stats_kind_tombstone',
          kDurableKindCsam => 'stats_kind_csam',
          kDurableKindCrash => 'stats_kind_crash',
          _ => 'stats_kind_feature',
        };
    String channelKey(int c) => switch (c) {
          1 => 'stats_channel_bug_log',
          2 => 'stats_channel_feature_requests',
          3 => 'stats_channel_moderation',
          _ => 'stats_channel_recovery',
        };
    return [
      _SectionHeader(l.get('stats_section_durable')),
      _StatTile(
        icon: Icons.verified_user,
        label: l.get('stats_verification'),
        value: l.get(verification),
        color: d.verification == kVerificationDiverging ? Colors.orange : null,
      ),
      _StatTile(
          icon: Icons.compare_arrows,
          label: l.get('stats_class_state'),
          value: classState),
      _StatTile(
          icon: Icons.inventory,
          label: l.get('stats_objects_held'),
          value: '${d.held}'),
      if (d.phone)
        _StatTile(
            icon: Icons.do_not_disturb_on,
            label: l.get('stats_not_held'),
            value: '${d.notHeld}'),
      // §25.8: phones show no sub-budget bars.
      if (!d.phone) ...[
        _StatTile(
          icon: Icons.pie_chart,
          label: l.get('stats_class_total'),
          value: _of(l, _formatBytes(d.totalBytes), _formatBytes(d.totalLimit)),
        ),
        budget('stats_budget_directory', d.directory),
        budget('stats_budget_deadline', d.deadline),
        budget('stats_budget_rolling', d.rolling),
        _SubHeader(l.get('stats_objects_by_type')),
        for (final e in d.byKind.entries)
          _StatTile(icon: Icons.label_outline, label: l.get(kindKey(e.key)), value: '${e.value}'),
        _SubHeader(l.get('stats_class_index')),
        for (final c in d.index)
          _StatTile(
            icon: Icons.list_alt,
            label: l.get(channelKey(c.channel)),
            value: c.bytes == null
                ? '${c.entries}'
                : l.tr('stats_index_value', {
                    'entries': '${c.entries}',
                    'bytes': _formatBytes(c.bytes!),
                  }),
          ),
      ],
    ];
  }

  // ── §25.9 ───────────────────────────────────────────────────────────
  /// Separate and labeled: its own framed block with the normative text.
  Widget _planeDSection(AppLocale l, ColorScheme cs, NetworkStats s) {
    final d = s.planeD;
    final r = s.router;
    final info = r?.routerInfo;
    final children = <Widget>[
      _SectionHeader(l.get('stats_section_plane_d')),
      _note(context, l.get('stats_plane_d_text')),
      if (d != null) ...[
        _StatTile(
          icon: Icons.router,
          label: l.get('stats_nat_type'),
          value: l.get(switch (d.natKind) {
            kNatOpen => 'stats_nat_open',
            kNatMapped => 'stats_nat_mapped',
            kNatCarrier => 'stats_nat_carrier',
            kNatTranslated => 'stats_nat_translated',
            _ => 'stats_unknown',
          }),
        ),
        _StatTile(
          icon: Icons.public,
          label: l.get('stats_public_address'),
          value: d.publicAddress ?? l.get('stats_unknown'),
        ),
        if (d.publicPort case final p?)
          _StatTile(
              icon: Icons.numbers,
              label: l.get('stats_public_port'),
              value: '$p'),
        _StatTile(
          icon: Icons.call,
          label: l.get('stats_callability'),
          value: l.get(d.callable ? 'stats_callable_yes' : 'stats_callable_punch'),
        ),
        _StatTile(
          icon: Icons.videocam,
          label: l.get('stats_d_sessions'),
          value: d.longestSession == null
              ? '${d.sessions}'
              : '${d.sessions} · ${_formatDuration(d.longestSession!)}',
        ),
      ],
      // S447 B-2: IPv4 evidenced behind CGNAT/DS-Lite — no colour of its own.
      if (r?.carrierNat ?? false)
        KeyedSubtree(
          key: const ValueKey('stats-cgnat-note'),
          child: _note(context, l.get('nat_wizard_cgnat_info')),
        ),
      // §25.9 "UPnP/PCP status": what the own router answered per family.
      if (r != null)
        KeyedSubtree(
          key: const ValueKey('stats-router-answer'),
          child: _StatTile(
            icon: Icons.router,
            label: l.get('port_mapping_title'),
            value: 'IPv4: ${l.get(_routerAnswerKey(r.ipv4))} · '
                'IPv6: ${l.get(_routerAnswerKey(r.ipv6))}',
          ),
        ),
      if (info != null && info.isNotEmpty)
        _StatTile(
          icon: Icons.info_outline,
          label: l.get('stats_router_info'),
          value: info.values.where((v) => v.isNotEmpty).join(' '),
        ),
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: DecoratedBox(
        key: const ValueKey('stats-plane-d'),
        decoration: BoxDecoration(
          border: Border.all(color: cs.outlineVariant),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }

  String _formatDuration(Duration d) {
    if (d.inDays > 0) return '${d.inDays}d ${d.inHours % 24}h';
    if (d.inHours > 0) return '${d.inHours}h ${d.inMinutes % 60}m';
    return '${d.inMinutes}m ${d.inSeconds % 60}s';
  }

  String _formatLatency(Duration d) {
    if (d.inSeconds < 1) return '${d.inMilliseconds} ms';
    if (d.inMinutes < 1) {
      return '${(d.inMilliseconds / 1000).toStringAsFixed(1)} s';
    }
    return _formatDuration(d);
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

/// §25.4, table "Health badge": `ready` green, `connecting` yellow,
/// `searching` red — without threshold logic of its own (§22.7.3).
/// The one source for every place that colours the readiness state (badge
/// and lead tile here, history chart, badge in the home header). Yellow is
/// the app's yellow (`Colors.amber`, docs/UI.md), not orange.
Color readinessColor(String readiness, ColorScheme cs) => switch (readiness) {
      kReadinessReady => Colors.green,
      kReadinessConnecting => Colors.amber,
      _ => cs.error,
    };

/// Text on a badge filled with [readinessColor]: white does not read on
/// yellow, so `connecting` carries black text.
Color readinessOnColor(String readiness) =>
    readiness == kReadinessConnecting ? Colors.black : Colors.white;

class _HealthBadge extends StatelessWidget {
  final String readiness;
  const _HealthBadge({required this.readiness});

  @override
  Widget build(BuildContext context) {
    final locale = AppLocale.read(context);
    final color = readinessColor(readiness, Theme.of(context).colorScheme);
    final label = switch (readiness) {
      kReadinessReady => locale.get('readiness_ready'),
      kReadinessConnecting => locale.get('readiness_connecting'),
      _ => locale.get('readiness_searching'),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Row(
        children: [
          Container(
            width: 12,
            height: 12,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 8),
          Text('${locale.get('stats_readiness')}: ',
              style: Theme.of(context).textTheme.bodyMedium),
          Text(label,
              style: TextStyle(color: color, fontWeight: FontWeight.bold)),
        ],
      ),
    );
  }
}

/// The text key of one router answer state (`RouterReport`, S447 B-2).
String _routerAnswerKey(String state) => switch (state) {
      kRouterGranted => 'router_answer_granted',
      kRouterRefused => 'router_answer_refused',
      kRouterNoAnswer => 'router_answer_no_answer',
      kRouterOff => 'router_answer_off',
      kRouterFirewallOff => 'router_answer_firewall_off',
      kRouterNoIpv6 => 'router_answer_no_ipv6',
      _ => 'router_answer_not_asked',
    };

class _StatTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final Color? color;

  /// A subordinate line under the label — for numbers whose meaning does
  /// NOT follow from the name.
  final String? note;

  const _StatTile({
    required this.icon,
    required this.label,
    required this.value,
    this.color,
    this.note,
  });

  @override
  Widget build(BuildContext context) {
    final valueStyle = TextStyle(
      fontWeight: FontWeight.bold,
      color: color,
      fontFamily: 'monospace',
    );
    // Problem 1 (S119): stat values are selectable (public IP etc.).
    final valueWidget = SelectableText(value, style: valueStyle);
    final noteWidget = note == null
        ? null
        : Text(note!,
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ));
    // S451 A-1: a value wider than [_kTrailingShare] of the row goes UNDER
    // the label — a trailing as wide as the tile trips the ListTile
    // assertion, and a long one squeezes the label.
    return LayoutBuilder(builder: (context, constraints) {
      final painter = TextPainter(
        text: TextSpan(
          text: value,
          style: DefaultTextStyle.of(context).style.merge(valueStyle),
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final fitsTrailing = !constraints.hasBoundedWidth ||
          painter.width <= constraints.maxWidth * _kTrailingShare;
      painter.dispose();
      if (fitsTrailing) {
        return ListTile(
          dense: true,
          leading: Icon(icon, size: 20, color: color),
          title: Text(label),
          subtitle: noteWidget,
          trailing: valueWidget,
        );
      }
      return ListTile(
        dense: true,
        leading: Icon(icon, size: 20, color: color),
        title: Text(label),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: valueWidget,
            ),
            ?noteWidget,
          ],
        ),
      );
    });
  }
}

/// The share of the row width a [_StatTile] value may take on one line
/// as `trailing`; a wider value goes under the label (S451 A-1).
const double _kTrailingShare = 0.45;

/// A sub-budget of §25.8 on a desktop: the figure, a bar against its bound
/// (§25.3 "Holdings chart": the capacity comes from the bounds of §21.3)
/// and the overflow line.
class _BudgetTile extends StatelessWidget {
  final String label;
  final String value;
  final double fraction;
  final String note;
  final bool warn;

  const _BudgetTile({
    required this.label,
    required this.value,
    required this.fraction,
    required this.note,
    required this.warn,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(child: Text(label)),
            SelectableText(value,
                style: const TextStyle(
                    fontWeight: FontWeight.bold, fontFamily: 'monospace')),
          ]),
          const SizedBox(height: 4),
          LinearProgressIndicator(
            value: fraction.clamp(0.0, 1.0),
            color: warn ? Colors.orange : cs.primary,
            backgroundColor: cs.surfaceContainerHighest,
          ),
          const SizedBox(height: 2),
          Text(note,
              style: TextStyle(
                  fontSize: 11,
                  color: warn ? Colors.orange : cs.onSurfaceVariant)),
        ],
      ),
    );
  }
}

/// The LOAD-BEARING metric of a section — set large, with a subordinate
/// line below. The colour comes from outside (§25.4: the readiness).
class _LeadStatTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final String note;
  final Color? color;
  final VoidCallback onTap;

  const _LeadStatTile({
    required this.icon,
    required this.label,
    required this.value,
    required this.note,
    required this.onTap,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(icon, size: 28, color: color),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: text.titleSmall),
                  const SizedBox(height: 2),
                  Text(
                    note,
                    style: text.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            // Plain Text: a SelectableText would swallow the tap.
            Text(
              value,
              style: text.titleLarge?.copyWith(
                fontWeight: FontWeight.bold,
                fontFamily: 'monospace',
                color: color,
              ),
            ),
            const SizedBox(width: 4),
            const Icon(Icons.chevron_right, size: 18),
          ],
        ),
      ),
    );
  }
}

class _Legend extends StatelessWidget {
  final Color color;
  final String text;
  const _Legend({required this.color, required this.text});

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 12, height: 4, color: color),
          const SizedBox(width: 6),
          Text(text, style: Theme.of(context).textTheme.bodySmall),
        ],
      );
}

class _SectionHeader extends StatelessWidget {
  final String title;
  const _SectionHeader(this.title);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        title,
        style: Theme.of(context).textTheme.titleSmall?.copyWith(
              color: Theme.of(context).colorScheme.primary,
            ),
      ),
    );
  }
}

class _SubHeader extends StatelessWidget {
  final String title;
  const _SubHeader(this.title);

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 2),
        child: Text(title, style: Theme.of(context).textTheme.labelLarge),
      );
}
