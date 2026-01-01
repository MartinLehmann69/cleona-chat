import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:cleona/main.dart';
import 'package:cleona/core/calls/group_call_manager.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/platform/app_paths.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/ui/components/called_identity_label.dart';
import 'package:cleona/ui/components/peer_video_status.dart';

/// Group Call Screen — shows participant video grid, timer, and controls.
///
/// Phase 3c UI features:
///   * Adaptive grid layout (1=fullscreen, 2-4=2x2, 5+=3-column)
///   * Active speaker highlighting (green border on highest audio level)
///   * Per-participant mute indicator (mic_off icon overlay)
///   * Service-wired mute/speaker/video toggles
///   * Health dashboard (RTT per participant)
///   * i18n for all visible strings
class GroupCallScreen extends StatefulWidget {
  final GroupCallInfo callInfo;
  final String groupName;

  /// The service that owns this group call (S417 C-3b, as
  /// `CallScreen.callService`). Null = the displayed identity's service
  /// (a call started from its chat, and IPC mode, where the `IpcClient`
  /// itself carries a call of another identity).
  final ICleonaService? callService;

  /// The own identity the group call arrived on (S418, C-3, as
  /// `CallScreen.calledIdentityName`). Null = not shown.
  final String? calledIdentityName;

  const GroupCallScreen({
    super.key,
    required this.callInfo,
    required this.groupName,
    this.callService,
    this.calledIdentityName,
  });

  @override
  State<GroupCallScreen> createState() => _GroupCallScreenState();
}

class _GroupCallScreenState extends State<GroupCallScreen> {
  Timer? _durationTimer;
  Duration _duration = Duration.zero;
  bool _muted = false;
  bool _speaker = false;
  DateTime? _speakerTappedAt;
  bool _autoPopScheduled = false;
  bool _showHealthDashboard = false;

  /// The service whose peer video states this screen listens to (as
  /// `CallScreen._voiceCapableService`): the in-process service, or on the
  /// desktop the IPC client, which the daemon tells every change (S461 V-2).
  ICleonaService? _mediaStateService;

  @override
  void initState() {
    super.initState();
    final state = widget.callInfo.state;
    // S462 W4-1 measurement (34a.W04): when the screen's first frame is laid
    // out, against the moment the screen was created (pushed).
    final created = DateTime.now();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      CLogger.get('gui-input', profileDir: AppPaths.dataDir).info(
          'group call screen first frame (state ${state.name}, '
          '${DateTime.now().difference(created).inMilliseconds} ms after creation)');
    });
    // S462 W4-1: the same call clock already runs while it rings, so the
    // missed-tick line below covers the ringing view too; the shown
    // duration only counts once the call is accepted ([_counting]).
    if (state == GroupCallState.inCall || state == GroupCallState.ringing) {
      _counting = state == GroupCallState.inCall;
      _startDurationTimer();
    }
  }

  int _lastTick = 0;

  /// Whether the call clock adds to [_duration] — only in the call itself.
  bool _counting = false;

  void _startDurationTimer() {
    _lastTick = 0;
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      // S426 W-3 measurement (34a.W04): missed ticks mean the UI isolate
      // stood still (Timer.tick counts the periods passed, not callbacks).
      if (t.tick - _lastTick > 1) {
        CLogger.get('gui-input', profileDir: AppPaths.dataDir).info(
            'group call: UI isolate missed ${t.tick - _lastTick - 1} clock tick(s)'
            '${_counting ? '' : ' while ringing'}');
      }
      _lastTick = t.tick;
      if (!mounted || !_counting) return;
      setState(() {
        _duration += const Duration(seconds: 1);
      });
    });
  }

  @override
  void dispose() {
    _durationTimer?.cancel();
    super.dispose();
  }

  /// A participant announced its own video state (§17.5) — the tile shows
  /// the reason instead of a frozen picture (see [_mediaStateService]).
  void _wirePeerVideoState(ICleonaService? service) {
    if (service == null) return;
    if (identical(_mediaStateService, service)) return;
    _mediaStateService = service;
    service.onPeerCallMediaStateChanged = (PeerCallMediaState state) {
      if (!mounted) return;
      final call = service.currentGroupCall;
      if (call == null || state.callIdHex != call.callId) return;
      setState(() {});
    };
  }

  /// The service this group call lives on — see [GroupCallScreen.callService].
  ICleonaService? _callService(CleonaAppState appState) =>
      widget.callService ?? appState.service;

  /// The speaker button shows the route the service reports, never an
  /// assumed state (S438, as in `CallScreen`) — except right after a tap,
  /// while the route switch and the daemon's answer are under way.
  void _syncSpeaker(CleonaAppState appState) {
    final tapped = _speakerTappedAt;
    if (tapped != null &&
        DateTime.now().difference(tapped) < const Duration(seconds: 2)) {
      return;
    }
    _speaker = _callService(appState)?.isSpeakerEnabled ?? false;
  }

  String _formatDuration(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (h > 0) return '$h:$m:$s';
    return '$m:$s';
  }

  /// Determine the active speaker: the joined participant with the highest
  /// audio level above a threshold (0.05 = ~1600 on int16 scale).
  String? _activeSpeakerHex(List<GroupCallParticipantInfo> participants) {
    String? bestHex;
    double bestLevel = 0.05; // minimum threshold
    for (final p in participants) {
      if (p.audioLevel > bestLevel) {
        bestLevel = p.audioLevel;
        bestHex = p.nodeIdHex;
      }
    }
    return bestHex;
  }

  @override
  Widget build(BuildContext context) {
    // Watched for the rebuild: every identity's service notifies the app
    // state of its group call changes (main.dart `_wireServiceCallbacks`).
    final appState = context.watch<CleonaAppState>();
    final currentCall = _callService(appState)?.currentGroupCall;
    _syncSpeaker(appState);
    _wirePeerVideoState(_callService(appState));
    final locale = AppLocale.read(context);

    if (currentCall == null || currentCall.state == GroupCallState.ended) {
      if (!_autoPopScheduled) {
        _autoPopScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
          }
        });
      }
    }

    // Call just got accepted -> (re)start the clock from this moment, so the
    // shown duration counts from the acceptance as before; a clock that ran
    // while ringing (measurement only) is replaced.
    if (currentCall?.state == GroupCallState.inCall && !_counting) {
      _counting = true;
      _durationTimer?.cancel();
      _startDurationTimer();
    }

    final isRinging = currentCall?.state == GroupCallState.ringing;
    final isInviting = currentCall?.state == GroupCallState.inviting;
    final joinedParticipants = currentCall?.participants
            .where((p) => p.state == ParticipantState.joined)
            .toList() ??
        [];
    final allParticipants = currentCall?.participants ?? [];
    final activeSpeaker = _activeSpeakerHex(joinedParticipants);

    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: SafeArea(
        child: Column(
          children: [
            // Header: group name + status
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  Icon(Icons.lock, size: 14,
                      color: Theme.of(context).colorScheme.primary),
                  const SizedBox(width: 4),
                  Text(
                    _formatDuration(_duration),
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(width: 8),
                  // Health dashboard toggle
                  if (currentCall?.state == GroupCallState.inCall)
                    GestureDetector(
                      onTap: () => setState(() =>
                          _showHealthDashboard = !_showHealthDashboard),
                      child: Icon(
                        Icons.monitor_heart_outlined,
                        size: 18,
                        color: _showHealthDashboard
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  const Spacer(),
                  Text(
                    '${widget.groupName}  ·  ${locale.get('group_call_participants_count').replaceAll('{count}', '${joinedParticipants.length}')}',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                ],
              ),
            ),

            // S451 LG-3: this device has no usable voice session — the same
            // line as the 1:1 call (`call_screen.dart`, captureUnavailable),
            // at the TOP like there: the bottom-anchored control row
            // ("Mikrofon" …) stays the only "Mikrofon" near the bottom.
            if (!isRinging && (currentCall?.captureUnavailable ?? false))
              Padding(
                key: const ValueKey('group-call-microphone-unavailable'),
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 4),
                child: Text(
                  locale.get('call_microphone_unavailable'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.error,
                      ),
                ),
              ),

            // Health dashboard (RTT per participant)
            if (_showHealthDashboard && currentCall?.state == GroupCallState.inCall)
              _buildHealthDashboard(context, locale, joinedParticipants),

            // Main content: video grid or participant list
            Expanded(
              child: (isRinging || isInviting)
                  ? _buildRingingLayout(context, locale, isRinging, allParticipants)
                  : _buildVideoGrid(context, locale, appState, currentCall,
                      joinedParticipants, activeSpeaker),
            ),

            // §17.7: video switched off past the video limit
            if (currentCall?.videoSwitchedOff ?? false)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Text(
                  locale.get('group_call_video_capped').replaceAll(
                      '{max}', '${GroupCallManager.maxParticipantsVideo}'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              ),

            // Controls
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: _buildControls(context, locale, appState, isRinging),
            ),
          ],
        ),
      ),
    );
  }

  /// Health dashboard: shows RTT and audio level per participant.
  Widget _buildHealthDashboard(BuildContext context, AppLocale locale,
      List<GroupCallParticipantInfo> participants) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            locale.get('group_call_health'),
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
          ),
          const SizedBox(height: 4),
          ...participants.map((p) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: Text(
                        p.displayName,
                        style: Theme.of(context).textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Expanded(
                      flex: 2,
                      child: _AudioLevelBar(level: p.audioLevel),
                    ),
                    const SizedBox(width: 8),
                    if (p.isMuted)
                      Icon(Icons.mic_off, size: 12,
                          color: Colors.red.shade300)
                    else
                      const SizedBox(width: 12),
                  ],
                ),
              )),
        ],
      ),
    );
  }

  /// Ringing/inviting layout: group icon + participant list.
  Widget _buildRingingLayout(BuildContext context, AppLocale locale,
      bool isRinging, List<GroupCallParticipantInfo> participants) {
    return Column(
      children: [
        const SizedBox(height: 24),
        CircleAvatar(
          radius: 48,
          backgroundColor: Theme.of(context).colorScheme.primaryContainer,
          child: Icon(Icons.group, size: 48,
              color: Theme.of(context).colorScheme.onPrimaryContainer),
        ),
        const SizedBox(height: 16),
        Text(
          widget.groupName,
          style: Theme.of(context).textTheme.headlineSmall,
        ),
        if (widget.calledIdentityName != null) ...[
          const SizedBox(height: 4),
          CalledIdentityLabel(name: widget.calledIdentityName!),
        ],
        const SizedBox(height: 4),
        Text(
          isRinging ? locale.get('group_call_incoming') : locale.get('group_call_waiting'),
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
        ),
        const SizedBox(height: 16),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: participants.length,
            itemBuilder: (_, i) => _ParticipantTile(participant: participants[i]),
          ),
        ),
      ],
    );
  }

  /// Video grid: 1=fullscreen, 2-4=2x2, 5+=3-column scrollable grid.
  Widget _buildVideoGrid(
      BuildContext context,
      AppLocale locale,
      CleonaAppState appState,
      GroupCallInfo? call,
      List<GroupCallParticipantInfo> joinedParticipants,
      String? activeSpeaker) {
    if (joinedParticipants.isEmpty) {
      return Center(child: Text(locale.get('group_call_no_participants')));
    }

    final count = joinedParticipants.length;
    final textures = appState.groupVideoTextures;

    if (count <= 1) {
      // Single participant: fullscreen
      final p = joinedParticipants.first;
      return _buildParticipantVideo(context, p,
          isActiveSpeaker: activeSpeaker == p.nodeIdHex,
          textureId: textures[p.nodeIdHex],
          peerState: _peerState(call, p.nodeIdHex));
    }

    // Grid layout
    final crossAxisCount = count <= 4 ? 2 : 3;
    return Padding(
      padding: const EdgeInsets.all(4),
      // S426 W-3 measurement (34a.W04): whether and when each scroll of the
      // grid arrives in the app.
      child: NotificationListener<ScrollEndNotification>(
        onNotification: (n) {
          CLogger.get('gui-input', profileDir: AppPaths.dataDir).info(
              'group call grid scrolled to ${n.metrics.pixels.round()} '
              'of ${n.metrics.maxScrollExtent.round()}');
          return false;
        },
        child: GridView.builder(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: crossAxisCount,
          crossAxisSpacing: 4,
          mainAxisSpacing: 4,
          childAspectRatio: 4 / 3,
        ),
        itemCount: count,
        itemBuilder: (_, i) {
          final p = joinedParticipants[i];
          return _buildParticipantVideo(context, p,
              isActiveSpeaker: activeSpeaker == p.nodeIdHex,
              textureId: textures[p.nodeIdHex],
              peerState: _peerState(call, p.nodeIdHex));
        },
      ),
      ),
    );
  }

  /// The notice of §17.7 for a participant's tile, or `null`. It never says
  /// through whom a pair runs (D-69 F-4 = B).
  String? _reachNotice(AppLocale locale, GroupCallParticipantInfo p) =>
      switch (p.reach) {
        GroupPeerReach.direct ||
        GroupPeerReach.pending ||
        GroupPeerReach.brokered =>
          null,
        GroupPeerReach.voiceOnly => locale
            .get('group_call_no_video_forwarding')
            .replaceAll('{name}', p.displayName),
        GroupPeerReach.noCommonContact =>
          locale.get('group_call_no_common_contact'),
        GroupPeerReach.noFreeForwarding => locale
            .get('group_call_no_free_forwarding')
            .replaceAll('{name}', p.displayName),
      };

  /// What [peerHex] last said about its own video in [call] (§17.5), or
  /// null — "nothing yet" is not "video off".
  PeerCallMediaState? _peerState(GroupCallInfo? call, String peerHex) {
    final service = _mediaStateService;
    if (service == null || call == null) return null;
    return service.peerCallMediaState(call.callId, peerHex);
  }

  /// Single participant video tile: shows the participant's picture (a
  /// Flutter texture from the group receiver, S442 GV-2) or the avatar, with
  /// active speaker highlighting and mute indicator. A participant that said
  /// its video is off shows the reason (§17.5) instead of a frozen picture.
  Widget _buildParticipantVideo(BuildContext context,
      GroupCallParticipantInfo participant,
      {bool isActiveSpeaker = false,
      int? textureId,
      PeerCallMediaState? peerState}) {
    final videoOff = peerState != null && !peerState.sendingVideo;
    final showPicture = textureId != null && !videoOff;
    final offOverlay =
        videoOff ? PeerVideoOffOverlay(reason: peerState.videoOffReason) : null;
    final notice = _reachNotice(AppLocale.read(context), participant);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 300),
      decoration: BoxDecoration(
        color: Colors.black87,
        borderRadius: BorderRadius.circular(8),
        border: isActiveSpeaker
            ? Border.all(color: Colors.green, width: 2.5)
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Picture or avatar
          if (showPicture)
            Texture(
                key: ValueKey('group_call_video_${participant.nodeIdHex}'),
                textureId: textureId)
          else
            Center(
              child: CircleAvatar(
                radius: 28,
                backgroundColor: Theme.of(context).colorScheme.primaryContainer,
                child: Text(
                  participant.displayName.isNotEmpty
                      ? participant.displayName[0].toUpperCase()
                      : '?',
                  style: TextStyle(
                    fontSize: 24,
                    color: Theme.of(context).colorScheme.onPrimaryContainer,
                  ),
                ),
              ),
            ),
          // §17.5: why this participant sends no picture, as it said itself.
          if (offOverlay != null)
            Positioned(
              top: 4,
              right: 4,
              child: Tooltip(
                message: AppLocale.read(context)
                    .get(offOverlay.i18nKey(offOverlay.reason)),
                child: Container(
                  key: ValueKey(
                      'group_call_video_off_${participant.nodeIdHex}'),
                  padding: const EdgeInsets.all(2),
                  decoration: BoxDecoration(
                    color: Colors.black54,
                    borderRadius: BorderRadius.circular(4),
                  ),
                  child: Icon(offOverlay.icon,
                      color: offOverlay.color, size: 14),
                ),
              ),
            ),
          // §17.7: how this participant is heard, where it is not plainly
          if (notice != null)
            Positioned(
              top: 4,
              left: 4,
              right: 4,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black54,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(
                  notice,
                  key: ValueKey('group_call_reach_${participant.nodeIdHex}'),
                  style: const TextStyle(color: Colors.amber, fontSize: 11),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          // Name + mute indicator overlay at bottom
          Positioned(
            bottom: 4,
            left: 4,
            right: 4,
            child: Row(
              children: [
                Flexible(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      participant.displayName,
                      style: const TextStyle(color: Colors.white, fontSize: 11),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                if (participant.isMuted) ...[
                  const SizedBox(width: 4),
                  Container(
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: const Icon(Icons.mic_off, color: Colors.red, size: 14),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// The own video button (owner S442 E-22, G-2 a): off at the start of
  /// every group call; a tap switches the camera on (the first tap asks for
  /// the camera permission on Android) and the next one off again. The state
  /// shown is the service's, never a local guess (S399 V-1).
  Widget _buildOwnVideoButton(AppLocale locale, ICleonaService service) {
    final sending = service.isGroupVideoSending;
    return _GroupCallButton(
      icon: sending ? Icons.videocam : Icons.videocam_off,
      label: sending
          ? locale.get('group_call_video_on')
          : locale.get('group_call_video_off'),
      active: !sending,
      onPressed: () {
        unawaited(service.toggleGroupVideo().then((_) {
          if (mounted) setState(() {});
        }));
      },
    );
  }

  Widget _buildControls(BuildContext context, AppLocale locale,
      CleonaAppState appState, bool isRinging) {
    if (isRinging) {
      return _ButtonRun(
        children: [
          _GroupCallButton(
            icon: Icons.call_end,
            label: locale.get('reject'),
            color: Colors.red,
            onPressed: () {
              _callService(appState)?.rejectGroupCall();
              Navigator.of(context).pop();
            },
          ),
          _GroupCallButton(
            icon: Icons.call,
            label: locale.get('accept'),
            color: Colors.green,
            onPressed: () {
              _callService(appState)?.acceptGroupCall();
            },
          ),
        ],
      );
    }

    return _ButtonRun(
      children: [
        _GroupCallButton(
          icon: _muted ? Icons.mic_off : Icons.mic,
          label: _muted ? locale.get('group_call_muted') : locale.get('group_call_microphone'),
          active: _muted,
          onPressed: () {
            setState(() => _muted = !_muted);
            _callService(appState)?.toggleMute();
          },
        ),
        // §17.7: not offered past the video limit.
        if (_callService(appState)?.currentGroupCall?.videoSwitchedOff ??
            false)
          _GroupCallButton(
            icon: Icons.videocam_off,
            label: locale.get('group_call_video_off'),
            active: true,
            onPressed: null,
          )
        // §17.5: no video path on this device — the button says so and does
        // nothing, instead of claiming a state. The desktop has one since
        // S461 V-1/V-2: its window carries the camera, the daemon reports
        // `ownVideoAvailable` like an in-process service.
        else if (!(_callService(appState)?.currentGroupCall?.ownVideoAvailable ??
                false))
          _GroupCallButton(
            icon: Icons.videocam_off,
            label: locale.get('call_video_off_unknown'),
            active: true,
            onPressed: null,
          )
        else
          _buildOwnVideoButton(locale, _callService(appState)!),
        _GroupCallButton(
          icon: _speaker ? Icons.volume_up : Icons.volume_down,
          label: locale.get('group_call_speaker'),
          active: _speaker,
          onPressed: () {
            setState(() {
              _speaker = !_speaker;
              _speakerTappedAt = DateTime.now();
            });
            _callService(appState)?.toggleSpeaker();
          },
        ),
        _GroupCallButton(
          icon: Icons.call_end,
          label: locale.get('leave'),
          color: Colors.red,
          onPressed: () {
            _callService(appState)?.leaveGroupCall();
            Navigator.of(context).pop();
          },
        ),
      ],
    );
  }
}

// ── Audio Level Bar ─────────────────────────────────────────────────────

class _AudioLevelBar extends StatelessWidget {
  final double level;
  const _AudioLevelBar({required this.level});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 6,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(3),
        child: LinearProgressIndicator(
          value: level.clamp(0.0, 1.0),
          backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
          valueColor: AlwaysStoppedAnimation<Color>(
            level > 0.5
                ? Colors.green
                : level > 0.1
                    ? Colors.yellow.shade700
                    : Theme.of(context).colorScheme.outline,
          ),
        ),
      ),
    );
  }
}

// ── Participant Tile (for ringing state) ─────────────────────────────

class _ParticipantTile extends StatelessWidget {
  final GroupCallParticipantInfo participant;

  const _ParticipantTile({required this.participant});

  @override
  Widget build(BuildContext context) {
    final stateIcon = switch (participant.state) {
      ParticipantState.joined => Icons.check_circle,
      ParticipantState.ringing || ParticipantState.invited => Icons.ring_volume,
      ParticipantState.left => Icons.call_end,
      ParticipantState.crashed => Icons.error_outline,
    };
    final stateColor = switch (participant.state) {
      ParticipantState.joined => Colors.green,
      ParticipantState.ringing || ParticipantState.invited => Colors.orange,
      ParticipantState.left => Colors.grey,
      ParticipantState.crashed => Colors.red,
    };

    return ListTile(
      leading: CircleAvatar(
        backgroundColor: Theme.of(context).colorScheme.primaryContainer,
        child: Text(
          participant.displayName.isNotEmpty
              ? participant.displayName[0].toUpperCase()
              : '?',
          style: TextStyle(
            color: Theme.of(context).colorScheme.onPrimaryContainer,
          ),
        ),
      ),
      title: Text(participant.displayName),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (participant.isMuted && participant.state == ParticipantState.joined)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Icon(Icons.mic_off, color: Colors.red.shade300, size: 16),
            ),
          Icon(stateIcon, color: stateColor, size: 20),
        ],
      ),
    );
  }
}

// ── Button Widget ─────────────────────────────────────────────────────

/// The run of call buttons across the full width. Spread like a [Row] with
/// [MainAxisAlignment.spaceEvenly] while they fit; when the labels do not
/// (large system text, long translations such as "Video unavailable") the
/// buttons wrap into a further run instead of running off the screen edge,
/// as in the 1:1 call (`call_screen.dart` `_ButtonRun`, S453 V-1). The full
/// width matters: the screen's [Column] hands a loose width, in which a bare
/// [Wrap] would shrink to its content and no longer spread.
class _ButtonRun extends StatelessWidget {
  final List<Widget> children;

  const _ButtonRun({required this.children});

  @override
  Widget build(BuildContext context) => SizedBox(
        width: double.infinity,
        child: Wrap(
          alignment: WrapAlignment.spaceEvenly,
          crossAxisAlignment: WrapCrossAlignment.center,
          runSpacing: 12,
          children: children,
        ),
      );
}

@visibleForTesting
Widget groupCallButtonForTesting(
        {required IconData icon,
        required String label,
        Color? color,
        required VoidCallback? onPressed}) =>
    _GroupCallButton(
        icon: icon, label: label, color: color, onPressed: onPressed);

class _GroupCallButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? color;
  final bool active;
  /// `null` draws the button disabled.
  final VoidCallback? onPressed;

  const _GroupCallButton({
    required this.icon,
    required this.label,
    this.color,
    this.active = false,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    const size = 48.0;
    final bgColor = color ??
        (active
            ? Theme.of(context).colorScheme.primaryContainer
            : Theme.of(context).colorScheme.surfaceContainerHighest);
    final fgColor = color != null
        ? Colors.white
        : (active
            ? Theme.of(context).colorScheme.onPrimaryContainer
            : Theme.of(context).colorScheme.onSurface);

    // The label belongs to the button: a tap on it (or on the gap) acts like
    // a tap on the round button, as in the 1:1 call (`call_screen.dart`
    // `_CallButton`). The round button keeps the one semantics node with the
    // label; the detector and the label text add none of their own.
    return GestureDetector(
      onTap: onPressed,
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            label: label,
            child: SizedBox(
              width: size,
              height: size,
              child: FloatingActionButton(
                heroTag: 'gc_$label',
                backgroundColor: bgColor,
                onPressed: onPressed,
                child: Icon(icon, color: fgColor, size: size * 0.45),
              ),
            ),
          ),
          const SizedBox(height: 4),
          ExcludeSemantics(
            // Centred under the button; a label wider than the screen
            // breaks within it instead of overflowing (S453 V-1).
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}
