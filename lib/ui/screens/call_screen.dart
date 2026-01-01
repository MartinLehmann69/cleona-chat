import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:cleona/main.dart';
import 'package:cleona/core/i18n/app_locale.dart';
import 'package:cleona/core/service/service_interface.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/service/cleona_service.dart'
    show CleonaService, PeerCallMediaState;
import 'package:cleona/ui/components/call_status.dart';
import 'package:cleona/ui/components/called_identity_label.dart';
import 'package:cleona/ui/components/peer_video_status.dart';

/// In-Call Screen — shows audio/video call with PiP layout and controls.
class CallScreen extends StatefulWidget {
  final CallInfo callInfo;
  final String peerDisplayName;

  /// The service that owns this call. Null = the displayed identity's
  /// service (an outgoing call from its chat, and IPC mode, where the
  /// `IpcClient` itself carries a call of another identity). In-process
  /// every identity runs its own service (v4_2 §4.5.1: "all identities at
  /// once"); a call to an identity that is not displayed lives only on
  /// that identity's service, and the screen must read and act on it there.
  final ICleonaService? callService;

  /// The own identity the call arrived on, named under the caller (S418,
  /// C-3). Null = not shown (one identity on the device, or an outgoing
  /// call from the displayed identity's chat).
  final String? calledIdentityName;

  const CallScreen({
    super.key,
    required this.callInfo,
    required this.peerDisplayName,
    this.callService,
    this.calledIdentityName,
  });

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  Timer? _durationTimer;
  Duration _duration = Duration.zero;
  bool _muted = false;

  /// What the speaker button shows — the route the service reports
  /// (`isSpeakerEnabled`), never an assumed "on": that showed the speaker as
  /// active while Android played through the earpiece, and the first tap
  /// changed nothing audible (S438, field log 22.11.2026).
  bool _speaker = false;
  DateTime? _speakerTappedAt;

  /// Takes the reported route, except right after a tap: the route switch
  /// and the daemon's answer need a moment, and the button must not jump
  /// back meanwhile.
  void _syncSpeaker() {
    final tapped = _speakerTappedAt;
    if (tapped != null &&
        DateTime.now().difference(tapped) < const Duration(seconds: 2)) {
      return;
    }
    _speaker = _callService?.isSpeakerEnabled ?? false;
  }

  void _toggleSpeaker() {
    setState(() {
      _speaker = !_speaker;
      _speakerTappedAt = DateTime.now();
    });
    _callService?.toggleSpeaker();
  }
  /// Own video on? In-process the SERVICE decides (S399, O-4): it turns the
  /// state off when the rate control gives up or the video never started,
  /// which a local flag toggled only by taps could not follow. Over IPC the
  /// daemon pushes no such change, so the tap-driven flag stays there.
  bool get _videoEnabled {
    final s = _callService;
    if (s is CleonaService) return !s.isVideoMuted;
    return _videoEnabledLocal;
  }

  bool _videoEnabledLocal = true;
  bool _frontCamera = true;
  bool _userInitiatedPop = false;
  bool _autoPopScheduled = false;

  // Remote video texture (set by VideoEngine callback via CleonaAppState)
  int? _remoteTextureId;

  // Cached so dispose() can unregister without a context lookup (Provider
  // reads are unreliable once the element starts unmounting).
  CleonaAppState? _appStateRef;

  /// The service this call lives on — see [CallScreen.callService].
  ICleonaService? get _callService =>
      widget.callService ?? _appStateRef?.service;

  // ── V1.6: what the peer last said about its own video (§10.6, V1.12) ──
  //
  // `onPeerCallMediaStateChanged`/`peerCallMediaState()` live on the
  // concrete `CleonaService` (cleona_service.dart), not on the
  // `ICleonaService` interface — `IpcClient` (the Linux/Windows daemon-split
  // GUI's view of the service, see `lib/core/ipc/ipc_client.dart`) does not
  // forward `CALL_MEDIA_STATE` yet. Gating on the concrete type (same
  // pattern as `main.dart:544`'s `_service is CleonaService` check) keeps
  // this correct rather than reaching for `dynamic`, which would throw on
  // `IpcClient` at runtime instead of doing nothing. The IPC gap is open:
  // BUGFIX_CURRENT.md AV-V1.12 §2.
  CleonaService? _voiceCapableService;
  PeerCallMediaState? _peerVideoState;

  @override
  void initState() {
    super.initState();
    if (widget.callInfo.state == CallState.inCall) {
      _startDurationTimer();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final appState = context.read<CleonaAppState>();
    if (!identical(_appStateRef, appState)) {
      _appStateRef = appState;
      // § F-B: only one CallScreen is ever active for a 1:1 call, so a
      // direct callback registration (rather than a broadcast stream) is
      // sufficient — see main.dart CleonaAppState.onRemoteVideoTextureChanged docs.
      appState.onRemoteVideoTextureChanged = _onRemoteTextureChanged;
      _wirePeerVideoState(_callService);
    }
  }

  /// Subscribes to peer video-off-reason updates when [service] is the
  /// in-process `CleonaService` — see the field doc on
  /// [_voiceCapableService] for why this is conditional.
  void _wirePeerVideoState(ICleonaService? service) {
    if (service is! CleonaService) return;
    if (identical(_voiceCapableService, service)) return;
    _voiceCapableService = service;
    service.onPeerCallMediaStateChanged = _onPeerCallMediaStateChanged;
    // The callback only fires on a *change* (cleona_service.dart), so any
    // state the peer already announced before this screen subscribed has to
    // be read explicitly here.
    final known = service.peerCallMediaState(_activeCallIdHex, _activePeerUserIdHex);
    if (known != null && mounted) {
      setState(() => _peerVideoState = known);
    }
  }

  void _onPeerCallMediaStateChanged(PeerCallMediaState state) {
    if (state.callIdHex != _activeCallIdHex) return;
    if (!mounted) return;
    setState(() => _peerVideoState = state);
  }

  /// Call id of the active/starting call, hex — `CallInfo.callId` is already
  /// hex-encoded (`CallSession.callIdHex`, `call_manager.dart`).
  String get _activeCallIdHex =>
      _callService?.currentCall?.callId ?? widget.callInfo.callId;

  /// For a 1:1 call the peer's user id equals `peerNodeIdHex`
  /// (`call_manager.dart:412`: "frame.senderUserId is the inviter's
  /// user-id (== peerNodeIdHex here...)").
  String get _activePeerUserIdHex =>
      _callService?.currentCall?.peerNodeIdHex ??
      widget.callInfo.peerNodeIdHex;

  void _startDurationTimer() {
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {
        _duration += const Duration(seconds: 1);
      });
    });
  }

  @override
  void dispose() {
    final appState = _appStateRef;
    if (appState != null) {
      // Instance-method tear-offs compare equal (==) across separate
      // tear-off expressions even though they aren't `identical` — only
      // clear if we're still the registered screen (guards against a
      // newer CallScreen having already taken over registration).
      if (appState.onRemoteVideoTextureChanged == _onRemoteTextureChanged) {
        appState.onRemoteVideoTextureChanged = null;
      }
    }
    if (_voiceCapableService != null &&
        _voiceCapableService!.onPeerCallMediaStateChanged ==
            _onPeerCallMediaStateChanged) {
      _voiceCapableService!.onPeerCallMediaStateChanged = null;
    }
    _durationTimer?.cancel();
    super.dispose();
  }

  String _formatDuration(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (h > 0) return '$h:$m:$s';
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    // Watched for the rebuild: every identity's service notifies the app
    // state of its call changes (main.dart `_wireServiceCallbacks`).
    final appState = context.watch<CleonaAppState>();
    final currentCall = _callService?.currentCall;
    _syncSpeaker();

    if (currentCall == null || currentCall.state == CallState.ended) {
      if (!_autoPopScheduled && !_userInitiatedPop) {
        _autoPopScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
          }
        });
      }
    }

    // Call just got accepted → start timer
    if (currentCall?.state == CallState.inCall && _durationTimer == null) {
      _startDurationTimer();
    }

    final isRinging = currentCall?.state == CallState.ringing;
    final isIncoming = currentCall?.direction == CallDirection.incoming;
    final isVideo = currentCall?.isVideo ?? widget.callInfo.isVideo;
    // §17.5 "desktop video calls remain audio-only": a device without a video
    // path (the service named `notSupported`) shows no camera, no own-video
    // toggle and no camera switch — the call runs as a voice call, and so is
    // it shown (S422 N-W33).
    final noVideoPath =
        currentCall?.ownVideoOffReason == CallVideoOffReason.notSupported;

    // Video call layout
    if (isVideo && !isRinging && !noVideoPath) {
      return _buildVideoCallLayout(context, appState, currentCall, isRinging, isIncoming);
    }

    // Audio-only call layout (same as before)
    return _buildAudioCallLayout(context, appState, isRinging, isIncoming);
  }

  Widget _buildVideoCallLayout(BuildContext context, CleonaAppState appState,
      CallInfo? currentCall, bool isRinging, bool isIncoming) {
    final locale = AppLocale.of(context);
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          // Remote video (fullscreen).
          //
          // §10.6/E2: a peer-announced "not sending" takes priority over any
          // stale frame or the plain avatar placeholder — three distinct
          // displays (userDisabled / bandwidthInsufficient / unspecified),
          // never one. `null` (no state heard yet) falls through to the
          // pre-existing frame-or-avatar behaviour unchanged — silence is
          // not "video off" (see `peerCallMediaState()`'s doc comment).
          Positioned.fill(
            child: (_peerVideoState != null && !_peerVideoState!.sendingVideo)
                ? PeerVideoOffOverlay(reason: _peerVideoState!.videoOffReason)
                : (_remoteTextureId != null
                    ? Texture(textureId: _remoteTextureId!)
                    : Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircleAvatar(
                              radius: 48,
                              backgroundColor: Colors.grey[800],
                              child: Text(
                                widget.peerDisplayName.isNotEmpty
                                    ? widget.peerDisplayName[0].toUpperCase()
                                    : '?',
                                style: const TextStyle(
                                    fontSize: 40, color: Colors.white),
                              ),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              widget.peerDisplayName,
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 20),
                            ),
                          ],
                        ),
                      )),
          ),

          // Scrims behind the top bar and the bottom controls: the bars draw
          // white text and translucent white buttons straight onto the
          // remote picture, and on a light picture they vanished (S429 run
          // 5, 33.G14: the remote picture on A was white where the bar
          // stands, "Mikrofon / Video / Kamera" and the duration unreadable;
          // S429-RCA-L5-33G14.md L5-33-1). S452 L2-A1: a scrim of a fixed
          // height from the screen edge does not follow the bars, which
          // stand inside the system insets — on Android, run 2 (04.12.),
          // the labels sat where only ~41 % black was left and measured
          // 2.2-2.9 : 1 over a white remote picture. So each bar gets its
          // own scrim: full cover behind the bar (insets included, so it
          // grows with them and with the text size) up past the button tops,
          // and a short fade beyond. Paint order: scrims, then the own
          // preview, then the bars — the preview is never darkened, and no
          // button ever lies under the preview. [_VideoChromeLayout] sizes
          // each scrim from its bar's laid-out height.
          // Guard: test/smoke/smoke_video_call_bar_contrast.dart.
          Positioned.fill(
            child: CustomMultiChildLayout(
              delegate: _VideoChromeLayout(),
              children: [
                LayoutId(
                  id: _VideoChrome.topScrim,
                  child: const _BarScrim(atTop: true),
                ),
                LayoutId(
                  id: _VideoChrome.bottomScrim,
                  child: const _BarScrim(atTop: false),
                ),
                LayoutId(
                  id: _VideoChrome.preview,
                  child: _buildOwnPreview(),
                ),
                LayoutId(
                  id: _VideoChrome.topBar,
                  child: _BarContent(
                    atTop: true,
                    child: _buildVideoTopBar(locale, currentCall),
                  ),
                ),
                LayoutId(
                  id: _VideoChrome.bottomBar,
                  child: _BarContent(
                    atTop: false,
                    child: _buildVideoBottomBar(locale),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Top bar of the video layout: duration + encryption.
  Widget _buildVideoTopBar(AppLocale locale, CallInfo? currentCall) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.lock, size: 14, color: Colors.green),
              const SizedBox(width: 4),
              Text(
                _formatDuration(_duration),
                style: const TextStyle(color: Colors.white, fontSize: 14),
              ),
              const Spacer(),
              Text(
                widget.peerDisplayName,
                style: const TextStyle(color: Colors.white70, fontSize: 14),
              ),
            ],
          ),
          // This device cannot capture and sends silence: the call
          // stands, but the peer does not hear the user. The same
          // line as in the audio layout; the colour is the one
          // this layout uses for a fact that is not a choice.
          if (currentCall?.captureUnavailable ?? false)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                locale.get('call_microphone_unavailable'),
                textAlign: TextAlign.center,
                style: const TextStyle(
                    color: PeerVideoOffOverlay.bandwidthColor, fontSize: 14),
              ),
            ),
        ],
      ),
    );
  }

  /// Bottom controls of the video layout. The top padding carries the full
  /// cover of the scrim past the button tops.
  ///
  /// The buttons wrap into further runs when their labels do not fit the
  /// width (large system text, long translations) instead of running off the
  /// screen edge (S453 V-1: at text x2 a [Row] here ran 367 dp past the edge,
  /// "Hang up" out of reach). The bar gets a tight width from
  /// [_VideoChromeLayout], so the [Wrap] spans the screen and
  /// [WrapAlignment.spaceEvenly] places a single run exactly like
  /// [MainAxisAlignment.spaceEvenly] did — at normal text the layout is
  /// unchanged. A taller bar keeps the scrim right: [_VideoChromeLayout]
  /// sizes the bottom scrim from the bar's laid-out height, so the full
  /// cover lies under every run, and the bar is still painted after the own
  /// preview, so where a second run reaches the preview the buttons lie on
  /// top and the preview is not darkened
  /// (test/smoke/smoke_video_call_bar_contrast.dart).
  Widget _buildVideoBottomBar(AppLocale locale) {
    return Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 24),
      child: Wrap(
        alignment: WrapAlignment.spaceEvenly,
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: 12,
        children: [
          _VideoCallButton(
            icon: _muted ? Icons.mic_off : Icons.mic,
            label: _muted ? locale.get('call_muted') : locale.get('call_microphone'),
            active: _muted,
            onPressed: () {
              setState(() => _muted = !_muted);
              _callService?.toggleMute();
            },
          ),
          _VideoCallButton(
            icon: _videoEnabled ? Icons.videocam : Icons.videocam_off,
            label: _videoEnabled ? locale.get('call_video') : locale.get('call_video_off_by_user'),
            active: !_videoEnabled,
            onPressed: _toggleVideo,
          ),
          _VideoCallButton(
            icon: Icons.cameraswitch,
            label: locale.get('call_switch_camera'),
            onPressed: _toggleCamera,
          ),
          _VideoCallButton(
            icon: _speaker ? Icons.volume_up : Icons.volume_down,
            label: locale.get('call_speaker'),
            active: _speaker,
            onPressed: _toggleSpeaker,
          ),
          _VideoCallButton(
            icon: Icons.call_end,
            label: locale.get('call_hangup'),
            color: Colors.red,
            onPressed: () async {
              _userInitiatedPop = true;
              await _callService?.hangup();
              if (!mounted) return;
              Navigator.of(context).pop();
            },
          ),
        ],
      ),
    );
  }

  /// Local video (PiP) — placed by [_VideoChromeLayout] at the bottom right,
  /// 16 dp from the side and 140 dp above the screen edge.
  Widget _buildOwnPreview() {
    return GestureDetector(
      onTap: _toggleCamera,
      child: Container(
        width: 120,
        height: 160,
        decoration: BoxDecoration(
          color: Colors.grey[900],
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white24, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: Center(
          child: Icon(
            _videoEnabled ? Icons.videocam : Icons.videocam_off,
            color: Colors.white54,
            size: 32,
          ),
        ),
      ),
    );
  }

  Widget _buildAudioCallLayout(BuildContext context, CleonaAppState appState,
      bool isRinging, bool isIncoming) {
    final locale = AppLocale.of(context);
    return Scaffold(
      backgroundColor: Theme.of(context).colorScheme.surface,
      body: SafeArea(
        child: Column(
          children: [
            const Spacer(flex: 2),

            // Peer avatar
            CircleAvatar(
              radius: 60,
              backgroundColor: Theme.of(context).colorScheme.primaryContainer,
              child: Text(
                widget.peerDisplayName.isNotEmpty
                    ? widget.peerDisplayName[0].toUpperCase()
                    : '?',
                style: TextStyle(
                  fontSize: 48,
                  color: Theme.of(context).colorScheme.onPrimaryContainer,
                ),
              ),
            ),
            const SizedBox(height: 24),

            // Peer name
            Text(
              widget.peerDisplayName,
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            if (widget.calledIdentityName != null) ...[
              const SizedBox(height: 4),
              CalledIdentityLabel(name: widget.calledIdentityName!),
            ],
            const SizedBox(height: 8),

            // Status text
            Text(
              switch (callStatusKey(_callService?.currentCall)) {
                final String key => locale.get(key),
                null => _formatDuration(_duration),
              },
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),

            // This device cannot capture and sends silence: the call stands,
            // but the peer does not hear the user.
            if (!isRinging &&
                (_callService?.currentCall?.captureUnavailable ?? false))
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
                child: Text(
                  locale.get('call_microphone_unavailable'),
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.error,
                      ),
                ),
              ),

            // Encryption indicator
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.lock, size: 14,
                    color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 4),
                Text(
                  locale.get('call_e2e_encrypted'),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                ),
              ],
            ),

            const Spacer(flex: 3),

            // Controls. Like the video bar, the buttons wrap instead of
            // running off the screen edge when their labels do not fit
            // (S453 V-1); the full width keeps a single run where the former
            // Row placed it.
            if (!isRinging) ...[
              _ButtonRun(
                children: [
                  _CallButton(
                    icon: _muted ? Icons.mic_off : Icons.mic,
                    label: _muted ? locale.get('call_muted') : locale.get('call_microphone'),
                    active: _muted,
                    onPressed: () {
                      setState(() => _muted = !_muted);
                      _appStateRef?.service?.toggleMute();
                    },
                  ),
                  _CallButton(
                    icon: _speaker ? Icons.volume_up : Icons.volume_down,
                    label: locale.get('call_speaker'),
                    active: _speaker,
                    onPressed: _toggleSpeaker,
                  ),
                ],
              ),
              const SizedBox(height: 32),
            ],

            // Action buttons
            if (isRinging && isIncoming) ...[
              _ButtonRun(
                children: [
                  _CallButton(
                    icon: Icons.call_end,
                    label: locale.get('reject'),
                    color: Colors.red,
                    onPressed: () {
                      _callService?.rejectCall();
                      Navigator.of(context).pop();
                    },
                  ),
                  _CallButton(
                    icon: Icons.call,
                    label: locale.get('accept'),
                    color: Colors.green,
                    onPressed: () {
                      _callService?.acceptCall();
                    },
                  ),
                ],
              ),
            ] else ...[
              _CallButton(
                icon: Icons.call_end,
                label: locale.get('call_hangup'),
                color: Colors.red,
                size: 72,
                onPressed: () async {
                  _userInitiatedPop = true;
                  await _callService?.hangup();
                  if (!mounted) return;
                  Navigator.of(this.context).pop();
                },
              ),
            ],

            const SizedBox(height: 48),
          ],
        ),
      ),
    );
  }

  void _toggleVideo() {
    setState(() {
      _videoEnabledLocal = !_videoEnabledLocal;
    });
    final service = _callService;
    if (service == null) {
      debugPrint('[call] toggleVideo: no active service — no-op');
      return;
    }
    // Pause/resume capture+send. No-op (with a debug log inside
    // CallService) on platforms/calls without an active video engine —
    // e.g. codec unavailable, or the call never negotiated video.
    service.toggleVideoMute();
  }

  void _toggleCamera() {
    final service = _callService;
    if (service == null) {
      debugPrint('[call] toggleCamera: no active service — no-op');
      return;
    }
    // Android-only today (VideoCaptureAndroid.switchCamera). Returns false
    // on platforms without a capture hook (Linux gray-frame isolate, iOS
    // with no camera handler yet) — CallService logs why at debug level.
    service.switchCamera().then((switched) {
      if (switched && mounted) {
        setState(() {
          _frontCamera = !_frontCamera;
        });
      }
    });
  }

  /// Called externally when the remote video texture changes.
  void _onRemoteTextureChanged(int? textureId) {
    if (mounted) {
      setState(() {
        _remoteTextureId = textureId;
      });
    }
  }
}

// ── Button Widgets ──────────────────────────────────────────────────

/// The layers of the video layout above the remote picture (S452 L2-A1), in
/// paint order — the order of the children of [_VideoChromeLayout].
enum _VideoChrome { topScrim, bottomScrim, preview, topBar, bottomBar }

/// Lays out the video layout's layers (S452 L2-A1). The bars are laid out
/// first, at full width and their own height (system inset and text size
/// included); each scrim then gets exactly its bar's height plus the fade,
/// so the full cover lies under the whole bar whatever the inset or the
/// text size. The own preview keeps its place: 16 dp from the right, 140 dp
/// above the bottom edge. Paint order is the child order: scrims below the
/// preview (never darkened), bars above it (no button under the preview).
class _VideoChromeLayout extends MultiChildLayoutDelegate {
  @override
  void performLayout(Size size) {
    final barWidth =
        BoxConstraints(minWidth: size.width, maxWidth: size.width, maxHeight: size.height);
    final topH = layoutChild(_VideoChrome.topBar, barWidth).height;
    positionChild(_VideoChrome.topBar, Offset.zero);
    final bottomH = layoutChild(_VideoChrome.bottomBar, barWidth).height;
    positionChild(_VideoChrome.bottomBar, Offset(0, size.height - bottomH));

    final topScrimH = math.min(topH + _barScrimFade, size.height);
    layoutChild(_VideoChrome.topScrim,
        BoxConstraints.tight(Size(size.width, topScrimH)));
    positionChild(_VideoChrome.topScrim, Offset.zero);
    final bottomScrimH = math.min(bottomH + _barScrimFade, size.height);
    layoutChild(_VideoChrome.bottomScrim,
        BoxConstraints.tight(Size(size.width, bottomScrimH)));
    positionChild(
        _VideoChrome.bottomScrim, Offset(0, size.height - bottomScrimH));

    final preview =
        layoutChild(_VideoChrome.preview, BoxConstraints.loose(size));
    positionChild(
        _VideoChrome.preview,
        Offset(size.width - 16 - preview.width,
            size.height - 140 - preview.height));
  }

  @override
  bool shouldRelayout(_VideoChromeLayout oldDelegate) => false;
}

/// The scrim under one bar: a full cover of [_barScrim] as high as the bar
/// (the layout gives it the bar's height plus [_barScrimFade]) and the fade
/// into the picture. Takes no touches. Measured over a white remote
/// picture: labels >= 4.5 : 1, symbols >= 3 : 1
/// (test/smoke/smoke_video_call_bar_contrast.dart).
class _BarScrim extends StatelessWidget {
  final bool atTop;

  const _BarScrim({required this.atTop});

  @override
  Widget build(BuildContext context) {
    const cover = Expanded(
      child: DecoratedBox(decoration: BoxDecoration(color: _barScrim)),
    );
    final fade = SizedBox(
      height: _barScrimFade,
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: atTop ? Alignment.topCenter : Alignment.bottomCenter,
            end: atTop ? Alignment.bottomCenter : Alignment.topCenter,
            colors: const [_barScrim, Color(0x00000000)],
          ),
        ),
      ),
    );
    return IgnorePointer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: atTop ? [cover, fade] : [fade, cover],
      ),
    );
  }
}

/// The content of one bar inside the SafeArea of its own screen edge — only
/// that inset: the other one would stretch the bar, and with it its scrim,
/// into the picture.
class _BarContent extends StatelessWidget {
  final bool atTop;
  final Widget child;

  const _BarContent({required this.atTop, required this.child});

  @override
  Widget build(BuildContext context) =>
      SafeArea(top: atTop, bottom: !atTop, child: child);
}

/// 80 % black: white70 labels over it measure ~7 : 1 even over a white
/// picture, the white70 symbols on their white12 buttons ~5 : 1.
const _barScrim = Color(0xCC000000);

/// Height of the fade from the cover into the picture (dp).
const double _barScrimFade = 48;

class _VideoCallButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? color;
  final bool active;
  final VoidCallback onPressed;

  const _VideoCallButton({
    required this.icon,
    required this.label,
    this.color,
    this.active = false,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final bgColor = color ?? (active ? Colors.white24 : Colors.white12);
    final fgColor = color != null ? Colors.white : (active ? Colors.white : Colors.white70);

    return GestureDetector(
      onTap: onPressed,
      behavior: HitTestBehavior.opaque,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            label: label,
            child: SizedBox(
              width: 48,
              height: 48,
              child: FloatingActionButton(
                heroTag: 'video_$label',
                backgroundColor: bgColor,
                elevation: 0,
                onPressed: onPressed,
                child: Icon(icon, color: fgColor, size: 22),
              ),
            ),
          ),
          const SizedBox(height: 4),
          // Centred under the button; a label wider than the screen breaks
          // within it instead of overflowing (S453 V-1).
          Text(
            label,
            textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white70, fontSize: 11),
          ),
        ],
      ),
    );
  }
}

/// A run of call buttons across the full width of the audio layout. Spread
/// like a [Row] with [MainAxisAlignment.spaceEvenly] while they fit; when the
/// labels do not (large system text, long translations) the buttons wrap
/// into a further run instead of running off the screen edge (S453 V-1).
/// The full width matters: a [Column] hands its children a loose width, in
/// which a bare [Wrap] would shrink to its content and no longer spread.
class _ButtonRun extends StatelessWidget {
  final List<Widget> children;

  const _ButtonRun({required this.children});

  @override
  Widget build(BuildContext context) => SizedBox(
        width: double.infinity,
        child: Wrap(
          alignment: WrapAlignment.spaceEvenly,
          crossAxisAlignment: WrapCrossAlignment.center,
          runSpacing: 16,
          children: children,
        ),
      );
}

class _CallButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color? color;
  final bool active;
  final double size;
  final VoidCallback onPressed;

  const _CallButton({
    required this.icon,
    required this.label,
    this.color,
    this.active = false,
    this.size = 56,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final bgColor = color ??
        (active
            ? Theme.of(context).colorScheme.primaryContainer
            : Theme.of(context).colorScheme.surfaceContainerHighest);
    final fgColor = color != null
        ? Colors.white
        : (active
            ? Theme.of(context).colorScheme.onPrimaryContainer
            : Theme.of(context).colorScheme.onSurface);

    return GestureDetector(
      onTap: onPressed,
      behavior: HitTestBehavior.opaque,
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
                heroTag: label,
                backgroundColor: bgColor,
                onPressed: onPressed,
                child: Icon(icon, color: fgColor, size: size * 0.45),
              ),
            ),
          ),
          const SizedBox(height: 8),
          // Centred under the button; a label wider than the screen breaks
          // within it instead of overflowing (S453 V-1).
          Text(
            label,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
