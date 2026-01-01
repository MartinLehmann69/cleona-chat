import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:cleona/core/calls/audio_mixer.dart';
import 'package:cleona/core/calls/collaboration/screen_share_manager.dart';
import 'package:cleona/core/calls/jitter_buffer.dart';
import 'package:cleona/core/calls/keyframe_request_gate.dart';
import 'package:cleona/core/calls/session_behaviour.dart';
import 'package:cleona/core/calls/voice_codec.dart';
import 'package:cleona/core/calls/voice_event_dispatch.dart';
import 'package:cleona/core/calls/voice_session.dart';
import 'package:cleona/core/calls/audio_permissions.dart';
import 'package:cleona/core/calls/call_consent.dart';
import 'package:cleona/core/calls/call_integration.dart';
import 'package:cleona/core/calls/call_manager.dart';
import 'package:cleona/core/calls/call_transport.dart';
import 'package:cleona/core/calls/bandwidth_estimator.dart';
import 'package:cleona/core/calls/plane_d_call_transport.dart';
import 'package:cleona/core/calls/loss_report.dart';
import 'package:cleona/core/calls/upload_probe.dart';
import 'package:cleona/core/calls/video_pipeline.dart' show VideoStartFailure;
import 'package:cleona/core/link_io/d_frame.dart';
// `d_socket.dart` stood here and was removed on 2026-09-03: the
// analyzer reported it as `unused_import`, and re-measured, not a single identifier from
// this library occurs in this file; where a comment names the D socket it
// is a reference, not use. The D plane stays reachable via `d_frame.dart`.
import 'package:cleona/core/calls/foreground_service.dart';
import 'package:cleona/core/calls/group_call_manager.dart';
import 'package:cleona/core/calls/group_call_session.dart';
import 'package:cleona/core/calls/group_video_receiver.dart';
import 'package:cleona/core/calls/video_fragments.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/core/util/hex.dart';
import 'package:cleona/core/service/notification_sound_service.dart';
import 'package:cleona/core/service/service_context.dart';
import 'package:cleona/core/service/app_version.dart';
import 'package:cleona/core/service/service_types.dart';
import 'package:cleona/core/service/harvest_event.dart';
import 'package:cleona/generated/proto/app_payloads.pb.dart' as proto;
import 'package:cleona/generated/proto/transport.pb.dart' as proto;

class CallService {
  final ServiceContext _ctx;
  final NotificationSoundService notificationSound;
  final CLogger _log;

  late final CallManager callManager;
  late final GroupCallManager groupCallManager;

  /// The one upload probe of this node (S368, task 2).
  ///
  /// **One, not two.** It measures the LINE, and that is the same whether
  /// a 1:1 call is currently running or a group call. Two probes
  /// would mean that the value falls back to `unknown` on switching between both paths
  /// — i.e. is empty precisely when a
  /// group call begins and the weighting would need it.
  ///
  /// Fed from both send paths: [sendLiveMediaFrame] (1:1) and
  /// `GroupCallManager._sendGroupLiveMediaFrame` (group), each only on
  /// success. Its limit comes from the receivers' loss reports
  /// ([_onLineLimit], §17.1.1) and is forgotten on a network change
  /// ([onNetworkChanged]). (Until S407-GALOSS this said "The value is NOT
  /// distributed — the control channel for that is missing (§17.1)"; the
  /// broker's room derived from it travels in `relayHave` since GA-P5.)
  final UploadProbe uploadProbe = UploadProbe();

  VoiceSession? _voiceSession;
  VoiceCodec? _captureCodec;
  VoiceCodec? _playbackCodec;
  Timer? _captureTimer;
  Int16List? _captureBuf;
  JitterBuffer? _jitterBuffer;

  /// The user's "mute" of the 1:1 call — held here, not only in the voice
  /// session: a tap while no session is open (permission dialog still up,
  /// or the device cannot capture) was lost, the screen showed "muted", and
  /// a session opened afterwards sent the microphone (S418, WIN 64.W02).
  /// Handed to every session that opens ([_startVoiceSession]); reset when
  /// the call ends ([_stopVoiceSession]).
  bool _micMuted = false;

  /// The user's "mute" of the group call — the same rule as [_micMuted] for
  /// the 1:1 call: held here, not only in the mixer. A tap before the mixer
  /// runs (the initiator while inviting, Android while the permission
  /// dialog is up) went to the 1:1 field: the screen showed "muted", the
  /// mixer started unmuted and sent the microphone, and the next 1:1 call
  /// began muted (S435, after S418 WIN 64.W02). Handed to every mixer that
  /// starts ([_startAudioMixer]); reset when the group call ends
  /// ([_stopAudioMixer]).
  bool _groupMicMuted = false;

  /// The caller `route_policy.dart`'s file doc says `RoutePolicy` needs but
  /// never gets on its own (S367): drains `VoiceSession.pollEvent()` on
  /// every capture tick and applies the resulting route switches. `null`
  /// outside an active voice session — see [_startVoiceSession]/
  /// [_stopVoiceSession].
  VoiceEventDispatcher? _voiceEventDispatcher;

  /// Writes the verification report of the open 1:1 voice session when it
  /// closes ([_writeVoiceReport]); one logger per session, `null` outside.
  VoiceReportLogger? _voiceReportLogger;

  AudioMixer? _audioMixer;
  dynamic _groupVideoEngine;
  GroupVideoInput? _groupVideoReceiver;
  Timer? _audioLevelTimer;

  // 1:1 video (§ F-B). `dynamic`: the engine is whatever [createVideoEngine]
  // builds — the in-process `VideoEngine` (Android, iOS; main.dart
  // `_wireServiceCallbacks`) or, in the desktop daemon, the relay's stand-in
  // that drives the engine in the window process (S461 V-1,
  // `ipc_video_relay.dart`). The same members either way.
  dynamic _videoEngine;
  bool _videoPaused = false;

  // Reassembly of the peer's fragmented 1:1 video (§17.1, S399); see
  // [_videoReassemblerFor].
  VideoFrameReassembler? _videoReassembler;
  CallSession? _videoReassemblyCall;

  // Callbacks forwarded from CleonaService
  void Function(CallInfo)? onIncomingCall;
  void Function(CallInfo)? onCallAccepted;
  void Function(CallInfo, String)? onCallRejected;
  void Function(CallInfo)? onCallEnded;

  /// §17.2 "Missed call": an outgoing 1:1 call ended unanswered
  /// (`CallManager.onMissedCall`) — the peer's UserID (hex), the `callId`
  /// and whether it was a video call. `CleonaService` sends the message.
  void Function(String peerHex, Uint8List callId, bool isVideo)? onMissedCall;

  /// §17.2 "Missed call" in a group call: a member's invitation ended
  /// unanswered (`GroupCallManager.onMissedCall`) — the member's UserID
  /// (hex), the group and the `callId`. `CleonaService` sends the message.
  void Function(String memberHex, String groupIdHex, Uint8List callId)?
      onMissedGroupCall;
  void Function(GroupCallInfo info)? onIncomingGroupCall;
  void Function(GroupCallInfo info)? onGroupCallStarted;
  void Function(GroupCallInfo info)? onGroupCallEnded;
  void Function(Uint8List serializedVideoFrame)? onVideoFrameReceived;
  void Function()? onKeyframeRequested;
  /// A group participant's video became renderable under [textureId], or is
  /// gone again when it is null. Replaces the superseded `onGroupVideoI420Frame`:
  /// pixels no longer cross the video ABI (I10), so what the UI gets is an
  /// opaque texture id for a Flutter `Texture` widget.
  void Function(String senderHex, int? textureId)? onGroupVideoTexture;
  dynamic Function(Uint8List callKey, void Function(Uint8List) onVideoFrame)?
      createVideoEngine;

  /// Builds the group video receiver (S461 V-1). `null`: the in-process
  /// [GroupVideoReceiver] (decoder and textures in this process). The
  /// desktop daemon hands in the relay's stand-in, so the decoder runs in
  /// the window process, where its textures can be shown.
  GroupVideoInput Function()? createGroupVideoReceiver;
  void Function()? onStateChanged;
  void Function(String callerName, String callId)? onPostCallNotificationAndroid;
  void Function()? onCancelCallNotificationAndroid;
  void Function(bool speaker)? onSetCallAudioModeAndroid;
  void Function()? onResetCallAudioModeAndroid;

  /// §10.4 "Session behaviour" (V1.10): AudioFocus / interruption handling +
  /// earpiece-only proximity monitoring (S367).
  ///
  /// Injected from `main.dart`, not called directly, for the same reason
  /// [callIntegration] is: `SessionBehaviourChannel`
  /// (`session_behaviour_channel.dart`) imports `package:flutter/services.dart`
  /// and therefore `dart:ui`, which this file must not pull in. The daemon
  /// (no system audio session to claim) simply leaves these `null` — every
  /// call site below already tolerates that (`?.call`), so a missing
  /// platform bridge degrades to "AudioFocus/proximity not managed", never a
  /// dropped call, exactly like [callIntegration]'s best-effort contract.
  ///
  /// [onRequestAudioFocus] / [onAbandonAudioFocus] bridge to
  /// `SessionBehaviourChannel.requestAudioFocus`/`.abandonAudioFocus`.
  /// [onSetProximityMonitoring] bridges to
  /// `SessionBehaviourChannel.setProximityMonitoring`, called with
  /// `shouldMonitorProximity(activeRoute)` at call start and after every
  /// `RoutePolicy` decision.
  Future<bool> Function()? onRequestAudioFocus;
  Future<void> Function()? onAbandonAudioFocus;
  void Function(bool enabled)? onSetProximityMonitoring;

  /// Fired whenever [SessionBehaviour] (owned by the active call's
  /// `VoiceEventDispatcher`) reports an actual interruption transition — a
  /// foreign call, Siri, or another app took the OS audio session, or gave
  /// it back. `null` outside an active call. Never fired for "no change".
  void Function(bool interrupted)? onCallInterruptionChanged;

  /// Whether the current call is considered interrupted by the OS audio
  /// session right now (architecture §10.4, "Interruption"). `false` when no
  /// call is active — an interruption cannot outlive the call it belongs to.
  bool get isCallInterrupted =>
      _voiceEventDispatcher?.sessionBehaviour.isInterrupted ?? false;

  /// Feeds one interruption event that arrived through
  /// `SessionBehaviourChannel.onInterruption` (Android `AudioFocusChangeListener`
  /// / Apple interruption notification, bridged rather than posted through
  /// the `cleona_voice` ABI queue — see `session_behaviour_channel.dart`'s
  /// file doc for why). `main.dart` calls this from that callback; a no-op
  /// outside an active voice session (the OS can report a focus change after
  /// this side already tore its session down — the bridge itself has no
  /// notion of "is a Cleona call still running").
  void feedVoiceInterruptionEvent(VoiceEventRecord event) =>
      _voiceEventDispatcher?.feedBridgedEvent(event);

  /// §10.4 stage 7 (V3.2): CallKit / self-managed `ConnectionService`.
  ///
  /// Injected, not constructed here, for the same reason [createVideoEngine]
  /// is: the `MethodChannel` implementation imports
  /// `package:flutter/services.dart` and therefore `dart:ui`, which this file
  /// must not pull in — `dart compile exe lib/service_daemon.dart` fails
  /// outright if it does. A Flutter-context caller (`main.dart`) assigns a
  /// `MethodChannelCallIntegration`; the daemon keeps the no-op, which is
  /// correct there anyway since it has no system call UI.
  ///
  /// Best-effort by construction — never load-bearing: every method answers
  /// `false` instead of throwing where the platform has no such concept
  /// (Linux, Windows, Android < API 26).
  ///
  /// The setter re-attaches the OS-intent callbacks. Without that, injecting
  /// the real implementation after [init] would silently drop them and the
  /// system UI's answer and hang-up buttons would do nothing — a failure that
  /// only shows up on a device, which is the worst place to find it.
  CallIntegration get callIntegration => _callIntegration;
  set callIntegration(CallIntegration value) {
    _callIntegration = value;
    _attachCallIntegrationCallbacks();
  }

  CallIntegration _callIntegration = NoopCallIntegration();

  // Until S392 a slot `resolveCallDisplayName` stood here, which was supposed to
  // resolve the real name of a contact into the call display of the OPERATING
  // SYSTEM. It was never filled — not on 4.2 and not on
  // 3.2.2 (there `call_service.dart:113`, assignment in the whole tree: none).
  // Removed instead of wired, owner decision 22.09.2026: what goes to the
  // operating system is the identifier on all platforms; real names
  // are shown only by the own UI. See [_osDisplayName].

  /// §10.4 stage 7 (V3.2). The OS drives these; they are requests, not
  /// confirmations. Each is routed into the SAME `CallManager` entry point the
  /// in-app buttons use, so there is exactly one answer path and one teardown
  /// path regardless of where the intent came from. Re-run whenever
  /// [callIntegration] is replaced.
  void _attachCallIntegrationCallbacks() {
    _callIntegration.onAnswerCall = (callId) {
      final call = callManager.currentCall;
      if (call == null || call.callIdHex != callId) return;
      callManager.acceptCall();
    };
    _callIntegration.onEndCall = (callId) {
      final call = callManager.currentCall;
      if (call == null || call.callIdHex != callId) return;
      // Ringing but not yet accepted is a rejection, anything later is a
      // hang-up — the same distinction the in-app UI makes.
      if (call.state == CallState.ringing &&
          call.direction == CallDirection.incoming) {
        callManager.rejectCall(reason: 'declined');
      } else {
        callManager.hangup();
      }
    };
  }

  /// What stands in the call display of the OPERATING SYSTEM: the shortened
  /// identifier of the peer, never a real name.
  ///
  /// This string leaves the application and lands in a store
  /// that Cleona no longer controls — on iOS in `CXHandle` and
  /// `localizedCallerName` (`ios/Runner/CallKitHandler.swift:212-213`) and
  /// thus in the phone's call list, on Android in
  /// `Connection.setCallerDisplayName(…, PRESENTATION_ALLOWED)`
  /// (`CleonaCallIntegration.kt:301`). It thus falls outside §4.5.3:
  /// everything Cleona knows about a human otherwise lies encrypted
  /// in its own storage.
  ///
  /// **That is why the identifier stands here, and the same on every platform**
  /// (owner decision 22.09.2026). The real name belongs in the own
  /// UI — for instance in the notification that
  /// [onPostCallNotificationAndroid] posts: Cleona shows that itself, it
  /// does not wander into the phone book.
  ///
  /// Shortened to eight characters, because a 64-character identifier is unreadable on a
  /// lock screen. That is the ONE place where this
  /// length is fixed for the way outside.
  static String _osDisplayName(String identifierHex) =>
      identifierHex.length >= 8 ? identifierHex.substring(0, 8) : identifierHex;

  String _displayNameFor(CallSession call) =>
      _osDisplayName(call.peerNodeIdHex);
  void Function(String reason)? onVideoUnavailable;

  /// Our OWN video in the running 1:1 video call changed (§17.5): the user
  /// switched it off or on ([toggleVideoMute]), the rate control gave up
  /// (`VideoEngine.onVideoShutdown`), or it never came up
  /// ([_startVideoEngine]). [reason] is meaningful only while [sendingVideo]
  /// is false.
  ///
  /// Fired once per change, never on a clock (Arbeitsregel 5). The service
  /// turns it into exactly one `CALL_MEDIA_STATE` to the peer
  /// (`CleonaService._announceOwnVideoState`). I12: this reports what WE
  /// send; nothing here reads or changes the peer's video.
  void Function(CallSession session, bool sendingVideo,
      CallVideoOffReason reason)? onOwnVideoStateChanged;

  /// The own video state last reported through [onOwnVideoStateChanged] for
  /// the running call — the dedup that makes "once per change" hold when two
  /// sources (user toggle, rate control) arrive at the same state.
  ({bool sending, CallVideoOffReason reason})? _ownVideoAnnounced;

  void _ownVideoState(CallSession session, bool sendingVideo,
      CallVideoOffReason reason) {
    final r = sendingVideo ? CallVideoOffReason.unspecified : reason;
    final last = _ownVideoAnnounced;
    if (last != null && last.sending == sendingVideo && last.reason == r) {
      return;
    }
    _ownVideoAnnounced = (sending: sendingVideo, reason: r);
    session.ownVideoOffReason = sendingVideo ? null : r;
    onOwnVideoStateChanged?.call(session, sendingVideo, r);
    // The GUI learns it from [CallInfo.ownVideoOffReason] (§17.5: no camera
    // on a device without a video path).
    onStateChanged?.call();
  }

  /// A call did not come about BECAUSE plane D cannot carry anything (§17):
  /// [startCall] or [acceptCall] refused, or the punch window of an accepted
  /// call found no carrying pair (§17.3).
  ///
  /// [reason] is what the UI names (i18n keys at [CallUnavailableReason]);
  /// [diagnostic] is the line from `CallTransport.mediaUnavailableReason` or
  /// `PunchOutcome.refusal` — log and support text, not translated.
  ///
  /// Forwarded by `CleonaService.onCallUnavailable`; the IPC server turns it
  /// into the event `call_unavailable`, and `main.dart` shows the hint in
  /// both modes. Not fired for a window that was cancelled by the end of
  /// its own call.
  void Function(CallUnavailableReason reason, String diagnostic)?
      onCallUnavailable;

  /// §10.4 / E5 — an inbound CALL_INVITE was refused because the caller runs
  /// a build that does not speak the new voice stack.
  ///
  /// Arguments: caller user-id hex, the advertised `major * 1000 + minor`
  /// (0 when the build predates the field), and the wire reason code
  /// [rejectReasonIncompatibleVersion]. The UI turns the code into text via
  /// the i18n key `call_rejected_incompatible_version`; the raw version is
  /// passed so a support view can show what the other side actually claimed.
  void Function(String callerUserIdHex, int callerAppMajorMinor, String reason)?
      onIncompatibleCallRejected;

  CallService(this._ctx, {required this.notificationSound, required this._log})
      :
        // The transport arises in the CONSTRUCTOR, not in `init()`.
        // As `late final` in `init()` it was a trap: `sendLiveMediaFrame`
        // is reachable without `init()` having run, and then ran into
        // a LateInitializationError instead of sending. In production the
        // service always calls `init()` first — but an assurance that only holds
        // through call order is exactly the class that AP-1
        // step 7 replaced at `NodeHost.start()` with a runtime guard.
        // Here the earliest construction time suffices:
        // everything needed hangs on the `_ctx`, which is already there.
        //
        // WITHOUT `dSocket` IN THE CONSTRUCTOR, and that is no longer a defect,
        // but the order: the D socket belongs to the NODE, and
        // that arises once per process, not per service. `attachV41`
        // supplies it afterwards (`attachCallDSocket` -> [attachDSocket]).
        // Until then — and permanently if V4.1 delivery is switched
        // off — `callTransport.mediaUnavailableReason` reports a reason
        // and [startCall] refuses with it, instead of setting up a call
        // that then stays silent.
        _planeDTransport = PlaneDCallTransport(
          profileDir: _ctx.profileDir,
          // `skipL3: true` is the class switch of the signalling.
          // The name is a V3 remnant; on the V4.1 line it chooses according to
          // §17.2 the HARVEST path (`sendeModus` -> `SendMode.secure`),
          // so that a device in the background can ring at all.
          sendSignalViaUser: (recipientUserId, type, payload) =>
              _ctx.sendToUser(
                recipientUserId: recipientUserId,
                messageType: type,
                payload: payload,
                skipL3: true,
              ),
        );

  /// The plane D API of this identity (§17). Public because the
  /// call managers need it; the implementation behind it is
  /// exchangeable.
  ///
  /// TWO HANDLES ON THE SAME OBJECT, and the reason is the contract:
  /// [callTransport] is the narrow plane D API from §17 ("call code does
  /// not access transport internals"), [_planeDTransport] is the concrete
  /// version. Registering the D socket is not a plane D OPERATION,
  /// but the setup of the transport itself — it therefore does not belong
  /// in `CallTransport` but here.
  CallTransport get callTransport => _planeDTransport;
  final PlaneDCallTransport _planeDTransport;

  /// Hooks in plane D of the node (§17.3/§17.4). Called by `attachV41`
  /// via `CleonaService.attachCallPlaneD` as soon as node and service
  /// both stand.
  void attachPlaneD(CallPlaneD? planeD) =>
      _planeDTransport.attachPlaneD(planeD);

  /// The network has changed (§17.4 path migration, S376/A-2).
  ///
  /// Called by `CleonaService.onNetworkChanged`. **For the same reason
  /// here and not in `CallTransport`** as [attachPlaneD] one line
  /// above: a network change is not a plane D OPERATION that the
  /// call code triggers, but an event at the transport itself. §17
  /// records that "call code does not access transport internals" —
  /// the narrow API therefore stays as it is.
  ///
  /// Without a running call the call costs zero packets.
  ///
  /// The upload probe forgets its measurement and its limit here
  /// (S407-GALOSS): Wi-Fi -> cellular changes the line by orders of
  /// magnitude, and the old number is not just old but wrong
  /// (`UploadProbe.reset`, which had no caller until then).
  void onNetworkChanged() {
    uploadProbe.reset();
    _planeDTransport.onNetworkChanged();
  }

  /// A loss report about our frames (§17.1.1, `loss_report.dart`).
  ///
  /// The 1:1 call: the loss and the round trip go into the video rate
  /// control (§17.5 "The target bitrate follows the measured available
  /// bandwidth and is tracked throughout the call"). Until S407-GALOSS
  /// `BandwidthEstimator.recordLost`/`updateRtt` had no caller in `lib/`: the
  /// loss rate was always 0 and the video never scaled down.
  void _onLossFeedback(String peerHex, LossFeedback feedback) {
    final call = callManager.currentCall;
    if (call == null || call.peerNodeIdHex != peerHex) return;
    final Object? estimator;
    try {
      estimator = (_videoEngine as dynamic)?.estimator;
    } catch (_) {
      return; // an engine without rate control
    }
    if (estimator is! BandwidthEstimator) {
      // The desktop daemon: the rate control runs with the engine in the
      // window process (S461 V-1); the report goes there.
      try {
        (_videoEngine as dynamic)
            ?.forwardLossReport(feedback.expected, feedback.lost, feedback.rttMs);
      } catch (_) {
        // An engine without rate control.
      }
      return;
    }
    estimator.recordLossReport(
        expected: feedback.expected, lost: feedback.lost);
    final rtt = feedback.rttMs;
    if (rtt != null) estimator.updateRtt(rtt);
  }

  /// The receivers' reports show this line's limit (§17.1.1, §17.7): the
  /// upload probe records it, and the broker of a running group call
  /// decides again (D-69: voice stays, video falls).
  void _onLineLimit(double lossFraction) {
    uploadProbe.recordCongestion(lossFraction: lossFraction);
    _log.info('Upload limit shown by loss reports: '
        '${uploadProbe.observe()} (§17.1.1)');
    groupCallManager.lineLimitShown();
  }

  void init() {
    callManager = CallManager(
      identity: _ctx.identity,
      transport: callTransport,
      contacts: _ctx.contacts,
      profileDir: _ctx.profileDir,
    );
    // S368: here stood `= minCallerAppMajorMinor` (3002). The node thus advertised
    // on the wire the SMALLEST ACCEPTED version as its own
    // — V4.1 announced itself as 3.2.0. That confuses "what am I" with "what
    // do I admit"; it was not a decision but an error in its
    // application. The node now reports its own version, derived
    // from `kCurrentAppVersion`.
    callManager.callerAppMajorMinor = ownAppMajorMinor;
    // Without `outLegs` (S357): the parameter solely carried the
    // INVITE repetition that §17.2 forbids.
    callManager.sendViaUser = (recipientUserId, type, payload) =>
        _ctx.sendToUser(
          recipientUserId: recipientUserId,
          messageType: type,
          payload: payload,
          skipL3: true,
        );
    _attachCallIntegrationCallbacks();

    callManager.onIncomingCall = (session) {
      callIntegration.reportIncomingCall(
        callId: session.callIdHex,
        displayName: _displayNameFor(session),
        hasVideo: session.isVideo,
      );
      onIncomingCall?.call(session.toCallInfo());
      onStateChanged?.call();
    };
    // §17.2: the ringback tone hangs on the first harvested RING_ACK, not
    // on sending the INVITE. Previously it ran from `startCall()` — against a
    // device of which nobody knew whether it was ever reached ("no fake
    // ringing against a device that was never reached").
    //
    // `onRemoteRinging` fires only for the FIRST ringing device; the
    // further RING_ACKs the manager only counts along. A second
    // tone start would be audible.
    callManager.onRemoteRinging = (session) {
      notificationSound.playRingback();
      onStateChanged?.call();
    };
    // §17.3: the punch window found no carrying address pair.
    //
    // THE CALL ENDS, and with a reason. The alternative would be a
    // conversation that looks established and stays silent — exactly the
    // version that `_mediaCarrierReady` rules out before the INVITE. Allowing it
    // here would mean making the same decision differently in the second
    // place.
    //
    // `onCallUnavailable` carries the text; §17.3 expressly demands a "clear message"
    // for the case without a shared address family.
    callManager.onMediaPathUnavailable = (session, reason) {
      // A hang-up cancels the running window (`forgetParticipant`), and the
      // cancelled window reports "nothing carried" for a call that is
      // already over. That is no refusal: the user (or the peer) ended it.
      if (session.state == CallState.ended ||
          !identical(callManager.currentCall, session)) {
        _log.debug('Layer D: window of an ended call reported: $reason');
        return;
      }
      _log.error('Layer D carries no media for '
          '${session.peerNodeIdHex.substring(0, 8)}: $reason');
      onCallUnavailable?.call(
          session.mediaPathNoCommonFamily
              ? CallUnavailableReason.noCommonConnectionType
              : CallUnavailableReason.noMediaPath,
          reason);
      unawaited(callManager.hangup());
    };
    callManager.onCallAccepted = (session) {
      _startVoiceSession(session);
      _startVideoEngine(session);
      // Only now is there audio. On Android this is what moves the Telecom
      // connection out of RINGING/DIALING — without it the system UI shows a
      // call that rings forever and the connection leaks.
      callIntegration.reportCallConnected(session.callIdHex);
      onCallAccepted?.call(session.toCallInfo());
      onStateChanged?.call();
    };
    callManager.onCallRejected = (session, reason) {
      // Same justification as with onCallEnded: every teardown path must stop the
      // tone, regardless of which entry it came through.
      onCancelCallNotificationAndroid?.call();
      try {
        notificationSound.stopRingtone();
      } catch (_) {}
      _stopVoiceSession(session);
      _stopVideoEngine();
      callIntegration.endCall(session.callIdHex);
      onCallRejected?.call(session.toCallInfo(), reason);
      onStateChanged?.call();
    };
    callManager.onCallEnded = (session) {
      // A-3 (2nd half): the ringtone MUST stop here, not only in the
      // user-initiated wrappers and the three wire handlers. The
      // 60 s ringing timeout calls `CallManager.rejectCall('timeout')` directly
      // on the manager and thus runs past `CallService.rejectCall()` —
      // that is where the stopRingtone() stands. Without this line the callback
      // does fire (A-3, 1st half), clears voice/video/telecom and leaves the
      // tone running: exactly the field symptom from MIGRATION §5.4.
      // Idempotent — stops a non-running loop without consequence.
      onCancelCallNotificationAndroid?.call();
      try {
        notificationSound.stopRingtone();
      } catch (_) {}
      _stopVoiceSession(session);
      _stopVideoEngine();
      // Unconditional: a locally ended call that is not reported leaves the OS
      // believing a call is still running.
      callIntegration.endCall(session.callIdHex);
      onCallEnded?.call(session.toCallInfo());
      onStateChanged?.call();
    };
    callManager.onMissedCall = (session) => onMissedCall?.call(
        session.peerNodeIdHex,
        Uint8List.fromList(session.callId),
        session.isVideo);

    // Receive-side keyframe recovery (mid-stream join / decode failures)
    // asks the peer for a fresh keyframe; the peer's video engine forces
    // one on its next captured/fed frame. Wired once — [_videoEngine] is
    // read dynamically at call time so this stays valid across calls.
    onKeyframeRequested = () {
      try {
        (_videoEngine as dynamic)?.forceKeyframe();
      } catch (_) {}
    };

    // The loss of the media path comes via the plane D API (§17.4: "10 s
    // without valid media frames end the session (UI: "connection lost"),
    // independent of signaling"). The transport fires it for the session
    // the 1:1 call armed (`CallTransport.watchMediaLoss`); the call ends
    // like any hang-up — local teardown first, then one HANGUP, so a peer
    // that is alive after all learns of it — and carries the end reason
    // the UI names.
    callTransport.onMediaPathLost = (peerHex) {
      final call = callManager.currentCall;
      if (call == null || call.peerNodeIdHex != peerHex) {
        // A group media pair (§17.4: "end that media pair, not the call").
        groupCallManager.mediaPairLost(peerHex);
        return;
      }
      _log.warn('Plane D: media path to ${peerHex.substring(0, 8)} lost '
          '(§17.4) — call is being ended');
      unawaited(callManager
          .hangup(reason: CallEndReason.connectionLost)
          .catchError((Object e, StackTrace st) {
        _log.error('Hang-up after media loss threw (detached): $e\n$st');
      }));
    };

    // The receive side of plane D (§17.1). A D-frame carries its
    // sequence number INSIDE the AEAD (`kind ‖ seq ‖ len`), and its
    // payload is the raw Opus frame — the encryption IS the AEAD
    // under the `call_key`. That is why nothing goes through a second
    // decryption here any more, unlike in `handleCallAudio`.
    callTransport.onMediaFrame = (peerHex, frame) {
      final call = callManager.currentCall;
      if (call == null || call.peerNodeIdHex != peerHex) {
        // ── THIS BRANCH WAS MISSING UNTIL S368 (05.09.2026) ────────────
        //
        // Here stood `return` — and thereby EVERY group frame fell away
        // silently, because `callManager.currentCall` is `null` in the
        // group call. The group path hung completely on the
        // `HarvestEvent` path of the delivery layer; a plane D frame
        // never reached it, no matter whether a session would have carried it.
        // The second half-sentence of the S368 finding "group calls deliver
        // NOTHING today": the RECEIVE SIDE was not wired either.
        groupCallManager.handleGroupMediaFrame(peerHex, frame);
        return;
      }
      switch (frame.kind) {
        case DFrameKind.voice:
          call.framesReceived++;
          _jitterBuffer?.push(
              AudioFrame(seqNum: frame.seq, data: frame.payload));
          _drainPlayback();
        case DFrameKind.video:
          // One D frame is one FRAGMENT (§17.1, S399); the decoder and the
          // counter see whole frames only.
          final whole = _videoReassemblerFor(call).add(frame.payload);
          if (whole == null) break;
          call.videoFramesReceived++;
          _feedVideoFrame(whole);
        case DFrameKind.stream:
          // §17.6 is the media stream lane, not the call. A
          // stream block has no business in a call session.
          _log.debug('Layer D: stream block in a call session of '
              '${peerHex.substring(0, 8)} — discarded (§17.6)');
        case DFrameKind.punch:
          // DOES NOT REACH THIS BRANCH, and the branch stands here nonetheless.
          // `PlaneDCallTransport` sifts out probes before [onMediaFrame] — they
          // have already done their work when `DSession._deliver` made
          // the carrying path from their origin (§17.3). The branch is
          // the assurance that a DIFFERENT transport version does not
          // accidentally put them into the JitterBuffer as speech; a
          // `default` would have done exactly that.
          _log.debug('Plane D: probe from ${peerHex.substring(0, 8)} passed through into '
              'the media layer — discarded (§17.3)');
        case DFrameKind.pathChallenge:
        case DFrameKind.pathResponse:
          // DOES NOT REACH THIS BRANCH EITHER, for the same reason as
          // the probe: `PlaneDCallTransport` sifts out path validation before
          // [onMediaFrame]. Its work is done before it would arrive
          // here — `DSession._deliver` has challenged or
          // answered (§17.4 + RFC 9000 §8.2). The branch stands here because
          // the `switch` has no `default`: it demanded exactly this
          // decision of S377, instead of silently putting the two new kinds
          // into the JitterBuffer as speech.
          _log.debug('Plane D: path validation from '
              '${peerHex.substring(0, 8)} passed through into the media layer '
              '— discarded (§17.4)');
        case DFrameKind.control:
          // DOES NOT REACH THIS BRANCH — the same assurance as with
          // `punch` one line above. `PlaneDCallTransport` diverts
          // control frames before [onMediaFrame] to [onControlRecord]
          // (§17.1.1: "It is **not** a media frame — it carries no media
          // and is never handed to a codec"). The branch stands here so that
          // a DIFFERENT transport version does not put a control frame into the
          // JitterBuffer as speech; a `default` would have done exactly
          // that.
          _log.debug('Plane D: control frame from ${peerHex.substring(0, 8)} '
              'passed through into the media layer — discarded '
              '(§17.1.1)');
      }
    };

    groupCallManager = GroupCallManager(
      identity: _ctx.identity,
      transport: callTransport,
      contacts: _ctx.contacts,
      getGroups: () => _ctx.groups,
      profileDir: _ctx.profileDir,
      uploadProbe: uploadProbe,
    );
    // §17.1.1: the control plane of the group call. It hangs here and
    // not on the 1:1 call, because only there does it have something to say —
    // tree assignment, speech level, readiness and RTT are information
    // about a GROUP. Set only after the manager has been built: a
    // control frame that arrived before it would have no recipient.
    callTransport.onControlRecord = groupCallManager.handleControlRecord;
    // §17.1.1 loss reports: the transport counts, reports and judges
    // (`loss_report.dart`); what follows from them is decided here.
    _planeDTransport.onLossFeedback = _onLossFeedback;
    _planeDTransport.onLineLimit = _onLineLimit;

    // No group video to a participant without a video path (S449 E-6,
    // [peerVideoPathChanged]).
    groupCallManager.peerHasNoVideoPath = peerHasNoVideoPath;
    // The same E5 version field as the 1:1 INVITE (S398-W2).
    groupCallManager.callerAppMajorMinor = ownAppMajorMinor;
    // The group of the call goes with every signal (§17.2, §16.2.2): to a
    // fellow member who is not a contact the seam sends it over the group
    // pair — as a call signal, steps 1 and 3 only — and the gate there
    // admits it only for a group both belong to (§15.7).
    groupCallManager.sendViaUser = (recipientUserId, type, payload,
            {groupId}) =>
        _ctx.sendToUser(
          recipientUserId: recipientUserId,
          messageType: type,
          payload: payload,
          groupId: groupId,
          skipL3: true,
        );
    groupCallManager.onIncomingGroupCall = (info) {
      onIncomingGroupCall?.call(info);
      onStateChanged?.call();
    };
    groupCallManager.onMissedCall = (memberHex, groupIdHex, callId) =>
        onMissedGroupCall?.call(memberHex, groupIdHex, callId);
    groupCallManager.onGroupCallStarted = (info) {
      _startAudioMixer(groupCallManager.currentGroupCall!);
      _startGroupVideo(groupCallManager.currentGroupCall!);
      onGroupCallStarted?.call(info);
      onStateChanged?.call();
    };
    groupCallManager.onGroupCallEnded = (info) {
      // A ringing group call can end by itself now (§17.2: 60 s, or the
      // initiator's HANGUP) — the tone and the notification end with it.
      // Idempotent, as in the 1:1 `onCallEnded`.
      onCancelCallNotificationAndroid?.call();
      try {
        notificationSound.stopRingtone();
      } catch (_) {}
      _stopAudioMixer();
      _stopGroupVideo();
      forgetPeersWithoutVideoPath(info.callId);
      onGroupCallEnded?.call(info);
      onStateChanged?.call();
    };
    groupCallManager.onParticipantChanged = (hex, state) {
      if (state == ParticipantState.joined) {
        // Participant indicator tone: join beep
        try { notificationSound.playParticipantJoined(); } catch (_) {}
        // §17.7: past the video limit, video goes off for this call.
        final session = groupCallManager.currentGroupCall;
        if (session != null &&
            session.applyVideoCap(GroupCallManager.maxParticipantsVideo)) {
          _log.info('Group call grew past '
              '${GroupCallManager.maxParticipantsVideo} participants — '
              'video switched off for this call (§17.7)');
          _stopGroupVideo();
        } else if (session != null) {
          // A late joiner learns this device's video state once (§17.5).
          _announceGroupVideoStateTo(session, hex);
        }
      } else if (state == ParticipantState.left ||
          state == ParticipantState.crashed) {
        // Participant indicator tone: leave beep
        try { notificationSound.playParticipantLeft(); } catch (_) {}
        _audioMixer?.removePeer(hex);
        _groupVideoReceiver?.removePeer(hex);
      }
      onStateChanged?.call();
    };
    // §17.7: a media pair, a broker or one of the three notices changed —
    // the tiles read it from the participant info.
    groupCallManager.onReachChanged = () => onStateChanged?.call();
    groupCallManager.onOwnSendKeyChanged = (ownKey, version) {
      _audioMixer?.updateOwnSendKey(ownKey, version);
      try {
        (_groupVideoEngine as dynamic)?.updateKey(ownKey);
      } catch (_) {}
    };
    groupCallManager.onPeerSendKey = (senderUserHex, key, version) {
      _audioMixer?.setPeerSendKey(senderUserHex, key, version: version);
      _groupVideoReceiver?.setPeerSendKey(senderUserHex, key);
    };
    groupCallManager.onScreenSharePresetChanged = (preset) {
      _applyScreenSharePreset(preset);
    };
    // ── THE WAY BACK INTO PLAYBACK (S369) ──────────────────────────
    //
    // Until now a group media frame from plane D ended in
    // forwarding. Only what came via the DELIVERY LAYER was played
    // (`handleCallGroupAudio`) — and exactly this path does not exist in V4.1:
    // §17.1, "media does **not** run in delivery cells". A node
    // thus forwarded for its children and heard nothing itself.
    groupCallManager.onGroupMediaBody = (senderHex, kind, body) {
      switch (kind) {
        case DFrameKind.video:
          // One group video frame is one FRAGMENT (§17.1, S442 GV-3); the
          // receiver puts each sender's frames back together.
          _groupVideoReceiver?.addFragment(
              senderHex, Uint8List.fromList(body));
        case DFrameKind.voice:
          _audioMixer?.addFrame(senderHex, Uint8List.fromList(body));
        case DFrameKind.stream:
        case DFrameKind.punch:
        case DFrameKind.control:
        case DFrameKind.pathChallenge:
        case DFrameKind.pathResponse:
          // Does not reach this way back — `handleGroupMediaFrame` is
          // only called for voice and video frames. The branch stands here
          // so that a new kind does not silently land in the mixer as sound;
          // a `default` would have done exactly that.
          _log.debug('Group media: ${kind.name} on the playback path from '
              '${senderHex.substring(0, 8)} — discarded');
      }
    };
  }

  Future<void> dispose() async {
    _stopAudioMixer();
    _stopGroupVideo();
    if (callManager.currentCall != null) {
      await callManager.hangup();
    }
    await groupCallManager.leaveGroupCall();
  }

  /// Can plane D carry media at all today (§17)?
  ///
  /// ── WHY THE QUESTION STANDS BEFORE THE INVITE AND NOT AFTER ──────────
  ///
  /// The signalling runs via the delivery layer (§17.2) and
  /// works. The media run via plane D (§17.1) and do not
  /// today: there is nobody who admits a plane D session
  /// (§17.3 punch window unbuilt, `LinkDemux.dAdmission` not set in `lib/`).
  /// Without this gate the INVITE would go out, the
  /// peer's device would ring, both pick up — and then nobody hears
  /// anything. A call that looks established and is silent is the
  /// worst version of all: it costs the peer a real
  /// reach for the device and delivers no hint of what is missing.
  ///
  /// The refusal is therefore LOUD: an `error` line with the reason,
  /// plus [onCallUnavailable]. No `false` without a name.
  bool _mediaCarrierReady(String what) {
    final reason = callTransport.mediaUnavailableReason;
    if (reason == null) return true;
    _log.error('$what rejected — Layer D carries no media: $reason');
    onCallUnavailable?.call(CallUnavailableReason.noMediaPath, reason);
    return false;
  }

  // ── 1:1 Calls ──────────────────────────────────────────────────────

  CallInfo? get currentCall => callManager.currentCall?.toCallInfo();

  Future<CallInfo?> startCall(String peerNodeIdHex, {bool video = false}) async {
    if (groupCallManager.currentGroupCall != null) {
      // S425 N4-1: this refusal used to be silent (33.A01 on 16.11.: a
      // group call that never ended swallowed the 1:1 call). The user is
      // told why, like at the refusals below (owner S425 „3 b“: the hint
      // after the release).
      _log.info('1:1 call to ${peerNodeIdHex.substring(0, 8)} not started — '
          'a group call is still running on this device');
      onCallUnavailable?.call(CallUnavailableReason.groupCallActive,
          'a group call is still running on this device');
      return null;
    }
    // §17 principle, RL-7, D-69: the INVITE carries this device's address
    // candidates (§17.3) — with "allow calls" off for this contact it does
    // not go out, and the user is told why instead.
    if (!callsAllowedWith(_ctx.contacts, peerNodeIdHex)) {
      _log.info('1:1 call to ${peerNodeIdHex.substring(0, 8)} not started — '
          'calls are not allowed with this contact (§17, RL-7)');
      onCallUnavailable?.call(CallUnavailableReason.callsNotAllowed,
          'calls not allowed with this contact');
      return null;
    }
    if (!_mediaCarrierReady('1:1 call')) return null;
    // §17.2: NO ringback tone here.
    //
    // Previously at this place stood `notificationSound.playRingback()`, with
    // the justification that the crypto pipeline (KEM + ML-DSA + PoW, 1-3 s on
    // the phone) must not delay the tone. That produced exactly what
    // §17.2, lines 5409-5413 rules out: "After placing the INVITE,
    // the caller shows ,reaching …' — **no** ringtone. Ringtone and the
    // 60-s answer timeout start only once the callee's `RING_ACK` cell has
    // been harvested … This means there is no fake ringing against a device
    // that was never reached."
    //
    // The tone now starts in [onRemoteRinging] (wired in the
    // constructor) as soon as the first RING_ACK has been harvested.
    //
    // **What is still missing here lies outside this work package:** the
    // visible display "reaching …". It needs a `CallState.reaching`
    // in `service_types.dart`, an i18n key in all 34 locales and
    // the display in `call_screen.dart` — three foreign files. Until then
    // the user sees the existing state and hears nothing until it
    // really rings.
    if (video) await _requestCameraForVideoCall();
    final session = await callManager.startCall(peerNodeIdHex, video: video);
    if (session == null) {
      return null;
    }
    // §10.4 stage 7: only after the invite actually went out — reporting an
    // outgoing call that then fails to start would leave a dialing entry in
    // the system UI with nothing to end it.
    callIntegration.reportOutgoingCall(
      callId: session.callIdHex,
      displayName: _displayNameFor(session),
      hasVideo: session.isVideo,
    );
    return session.toCallInfo();
  }

  Future<void> acceptCall() async {
    onCancelCallNotificationAndroid?.call();
    await notificationSound.stopRingtone();
    // §17 principle, RL-7, D-69: the ANSWER carries this device's address
    // candidates (§17.3). Switched off while it rang (or the contact went
    // away), picking up declines instead — the switch is the later word.
    final ringing = callManager.currentCall;
    if (ringing != null &&
        ringing.direction == CallDirection.incoming &&
        !callsAllowedWith(_ctx.contacts, ringing.peerNodeIdHex)) {
      _log.info('Call from ${ringing.peerNodeIdHex.substring(0, 8)} not '
          'answered — calls are not allowed with this contact (§17, RL-7)');
      await callManager.rejectCall(reason: 'declined');
      return;
    }
    // The same gate as with [startCall], and it is NOT
    // superfluous here: the caller can run an older version in which
    // the media still ran differently. Accepting and then staying silent would be the
    // worst answer. Instead the regular refusal with reason —
    // §17.2 provides it as an ordinary cell, and the caller sees
    // "refused" instead of endless "ringing".
    if (!_mediaCarrierReady('Call answer')) {
      await callManager.rejectCall(reason: kCallRejectMediaUnavailable);
      return;
    }
    // If the caller hangs up while the dialog stands open, the accept below
    // is a no-op: CallManager.acceptCall only answers a call still ringing.
    if (ringing != null &&
        ringing.direction == CallDirection.incoming &&
        ringing.isVideo) {
      await _requestCameraForVideoCall();
    }
    await callManager.acceptCall();
  }

  /// §23.2: CAMERA is requested at the first video call — when the user
  /// starts one or accepts one in the app, BEFORE the INVITE/ANSWER goes out,
  /// so this dialog never coincides with the RECORD_AUDIO dialog of
  /// [_startVoiceSession]. Asked only on a user action, never in a loop; after
  /// repeated refusals Android itself stops showing the dialog.
  ///
  /// A refusal keeps the call (§23.1 point 2, graceful failure): the video
  /// engine then finds no CAMERA, ends in `startFailed`, own video is off and
  /// the peer is told (§17.5). The next video call asks again.
  ///
  /// The answer from the system call UI (`onAnswerCall`, e.g. a headset
  /// button) does not come through here: no Activity is guaranteed to be in
  /// front there, so no dialog is shown and the call connects without own
  /// video, as above.
  Future<void> _requestCameraForVideoCall() async {
    if (!Platform.isAndroid) return;
    final granted = await AudioPermissions.requestCamera();
    if (!granted) {
      _log.warn('CAMERA permission denied — video call continues without '
          'own video');
    }
  }

  Future<void> rejectCall({String reason = 'declined'}) async {
    onCancelCallNotificationAndroid?.call();
    await notificationSound.stopRingtone();
    await callManager.rejectCall(reason: reason);
  }

  Future<void> hangup() async {
    await notificationSound.stopAll();
    await callManager.hangup();
  }

  /// Whether "mute" belongs to the group call: its mixer runs, or a group
  /// call is under way without a 1:1 call (inviting, or accepted while the
  /// mixer is still starting).
  bool get _groupMuteApplies {
    if (_audioMixer != null) return true;
    if (callManager.currentCall != null) return false;
    final group = groupCallManager.currentGroupCall;
    return group != null && group.state != GroupCallState.ended;
  }

  bool get isMuted {
    if (_groupMuteApplies) return _groupMicMuted;
    return _micMuted;
  }

  void toggleMute() {
    if (_groupMuteApplies) {
      _groupMicMuted = !_groupMicMuted;
      _audioMixer?.muted = _groupMicMuted;
      return;
    }
    _micMuted = !_micMuted;
    _voiceSession?.micMuted = _micMuted;
  }

  /// Read from the route the voice session reports, not from a flag of our
  /// own: a flag that started at "on" showed the speaker as active while
  /// Android played through the earpiece, so the first tap switched to the
  /// earpiece and nothing audible changed (S438, field log 22.11.2026).
  bool get isSpeakerEnabled {
    if (_audioMixer != null) return _audioMixer!.isSpeakerEnabled;
    final session = _voiceSession;
    if (session == null) return false;
    try {
      return session.getReport().outputIsSpeaker;
    } on VoiceSessionException {
      return false;
    }
  }

  void toggleSpeaker() {
    if (_audioMixer != null) {
      _audioMixer!.speakerEnabled = !_audioMixer!.isSpeakerEnabled;
    } else if (_voiceSession != null) {
      final route =
          isSpeakerEnabled ? VoiceRoute.earpiece : VoiceRoute.speaker;
      final rc = _voiceSession!.setRoute(route);
      if (rc < 0) {
        _log.debug('setRoute(${route.logName}) returned $rc');
      }
    }
  }

  // ── Group Calls ─────────────────────────────────────────────────

  GroupCallInfo? get currentGroupCall =>
      groupCallManager.currentGroupCall?.toGroupCallInfo();

  Future<GroupCallInfo?> startGroupCall(String groupIdHex,
      {Set<String>? invitees}) async {
    if (callManager.currentCall != null) return null;
    if (!_mediaCarrierReady('Group call')) return null;
    final session = await groupCallManager.startGroupCall(groupIdHex,
        invitees: invitees);
    return session?.toGroupCallInfo();
  }

  Future<void> acceptGroupCall() => groupCallManager.acceptGroupCall();

  Future<void> rejectGroupCall({String reason = 'declined'}) =>
      groupCallManager.rejectGroupCall(reason: reason);

  Future<void> leaveGroupCall() async {
    _stopAudioMixer();
    _stopGroupVideo();
    await groupCallManager.leaveGroupCall();
  }

  Future<void> rejoinGroupCall() async {
    await groupCallManager.rejoinGroupCall();
    final session = groupCallManager.currentGroupCall;
    if (session != null && session.state == GroupCallState.inCall) {
      await _startAudioMixer(session);
      await _startGroupVideo(session);
    }
  }

  Future<void> _startAudioMixer(GroupCallSession session) async {
    if (Platform.isAndroid) {
      final granted = await AudioPermissions.requestRecordAudio();
      if (!granted) {
        _log.warn('RECORD_AUDIO permission denied — group call audio disabled');
        _setGroupCaptureUnavailable(session, true);
        return;
      }
    }
    if (Platform.isAndroid) {
      await ForegroundServiceControl.promoteForCall();
    }
    if (session.ownSendKey == null) return;
    try {
      _audioMixer = AudioMixer(
        ownSendKey: session.ownSendKey!,
        profileDir: _ctx.profileDir,
        ownSendKeyVersion: session.ownSendKeyVersion,
      );
      // A "mute" tapped before the mixer existed holds (as the 1:1 call in
      // [_startVoiceSession]; the mixer reads it on every capture tick, so
      // setting it before start() is the same path).
      if (_groupMicMuted) _audioMixer!.muted = true;
      session.peerSendKeys.forEach((hex, k) =>
          _audioMixer!.setPeerSendKey(hex, k.key, version: k.version));
      // §17.2: a participant that misses a sender's key asks that sender once.
      _audioMixer!.onSenderKeyMissing = groupCallManager.askForSendKey;
      _audioMixer!.onAudioFrame = (encryptedFrame) {
        groupCallManager.sendGroupAudioFrame(encryptedFrame);
      };
      _audioMixer!.onSpeakerToggle = (speaker) {
        onSetCallAudioModeAndroid?.call(speaker);
      };
      // Mode before stream-open — see _startVoiceSession for the rationale.
      onSetCallAudioModeAndroid?.call(true);
      final started = await _audioMixer!.start();
      // S451 LG-3: as the 1:1 call (captureUnavailable) — without a voice
      // session this device neither captures nor plays, and the user is
      // told so.
      _setGroupCaptureUnavailable(session, !started);
      session.audioBackend = _audioMixer!.backendLibrary;
      // Poll audio levels at 4 Hz for active speaker detection + mute inference.
      _audioLevelTimer?.cancel();
      _audioLevelTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
        final mixer = _audioMixer;
        if (mixer == null || !mixer.isRunning) return;
        final levels = mixer.peerAudioLevels;
        // The own level for the control star (§17.1.1): a leaf reports it
        // to the root, the root aggregates it.
        groupCallManager.ownAudioLevel = mixer.ownAudioLevel;
        for (final entry in levels.entries) {
          groupCallManager.updateParticipantAudioLevel(entry.key, entry.value);
          // Infer mute: sustained silence (level < 0.001) across consecutive polls.
          groupCallManager.updateParticipantMuteState(entry.key, entry.value < 0.001);
        }
        // Same local tick, no network: what this device heard of whom.
        for (final entry in mixer.peerHearing.entries) {
          groupCallManager.updateParticipantHearing(entry.key, entry.value);
        }
      });
    } catch (e) {
      _log.error('Audio mixer start failed: $e');
      _setGroupCaptureUnavailable(session, true);
    }
  }

  /// Sets [GroupCallSession.captureUnavailable] and redraws the surface
  /// when it changes (S451 LG-3).
  void _setGroupCaptureUnavailable(GroupCallSession session, bool unavailable) {
    if (session.captureUnavailable == unavailable) return;
    session.captureUnavailable = unavailable;
    onStateChanged?.call();
  }

  void _stopAudioMixer() {
    _audioLevelTimer?.cancel();
    _audioLevelTimer = null;
    try {
      _audioMixer?.stop();
    } catch (e) {
      _log.warn('AudioMixer stop threw (swallowed): $e');
    }
    _audioMixer = null;
    _groupMicMuted = false;
    onResetCallAudioModeAndroid?.call();
    if (Platform.isAndroid) {
      ForegroundServiceControl.demoteAfterCall();
    }
  }

  /// Our OWN video in the running group call changed (§17.5): the user
  /// switched it on or off ([toggleGroupVideo]), it could not start, or this
  /// process has no video path at all. [recipients] are the joined
  /// participants to tell — all of them on a change, one on a late join.
  ///
  /// Fired once per change, never on a clock (Arbeitsregel 5). The service
  /// turns it into one `CALL_MEDIA_STATE` per recipient
  /// (`CleonaService._announceOwnGroupVideoState`). I12: this reports what WE
  /// send; nothing here reads or changes a peer's video.
  void Function(GroupCallSession session, List<String> recipients,
      bool sendingVideo, CallVideoOffReason reason)? onOwnGroupVideoStateChanged;

  /// The own group video state last announced in the running group call —
  /// the dedup that makes "once per change" hold, and what a participant
  /// who joins later is told ([_announceGroupVideoStateTo]).
  ({bool sending, CallVideoOffReason reason})? _groupOwnVideoAnnounced;

  /// The joined participants this device can tell its video state: those it
  /// may hold a media pair with (§17.7, a contact with call consent), and —
  /// since S442 (owner E-24, "GV-1 a") — every fellow member that is no
  /// contact, over the group pair (§17.2 "To a fellow member who is not a
  /// contact, the signals of a call in their group go over the group pair";
  /// [_reachedOverGroupPair]). Its picture reaches it through a broker
  /// (§17.7), and without the state it would not learn why none comes.
  /// Since S442 (owner E-28, "GV-2' a") also a contact WITHOUT call consent,
  /// over the contact way: the state carries no address and no Plane D
  /// material — call consent keeps guarding those (§17.3,
  /// `GroupCallManager._callPairAdmissible`) — and the receiver checks no
  /// consent for it (`CleonaService.handleCallMediaState`). So every joined
  /// participant: a contact over the contact way, any other member over
  /// the group pair.
  List<String> _groupVideoStateRecipients(GroupCallSession session) => [
        for (final hex in session.joinedParticipantIds)
          if (hex != _ctx.identity.userIdHex) hex,
      ];

  /// Whether a signal of the group call to [peerHex] goes over the group
  /// pair: [peerHex] is no contact at all — the seam takes the group pair
  /// exactly then (`CleonaService._myceliumFrameSend`, `contact == null`).
  /// A contact without call consent is not reached this way: it is a
  /// contact, and the seam sends to it as one.
  bool _reachedOverGroupPair(String peerHex) =>
      !_ctx.contacts.containsKey(peerHex);

  void _announceGroupVideoState(GroupCallSession session, bool sendingVideo,
      CallVideoOffReason reason) {
    final r = sendingVideo ? CallVideoOffReason.unspecified : reason;
    final last = _groupOwnVideoAnnounced;
    if (last != null && last.sending == sendingVideo && last.reason == r) {
      return;
    }
    _groupOwnVideoAnnounced = (sending: sendingVideo, reason: r);
    final recipients = _groupVideoStateRecipients(session);
    if (recipients.isEmpty) return;
    onOwnGroupVideoStateChanged?.call(session, recipients, sendingVideo, r);
  }

  /// A participant joined after this device announced its video state: it
  /// gets the current state once (event-driven, Arbeitsregel 5).
  void _announceGroupVideoStateTo(GroupCallSession session, String hex) {
    final last = _groupOwnVideoAnnounced;
    if (last == null) return;
    // E-28 "GV-2' a": every joined participant, see
    // [_groupVideoStateRecipients].
    if (hex == _ctx.identity.userIdHex) return;
    onOwnGroupVideoStateChanged
        ?.call(session, [hex], last.sending, last.reason);
  }

  /// Starts the group video side when the call is running (§17.5, §17.7;
  /// S442 GV-1, owner E-22).
  ///
  /// **Capability, not platform.** Until S442 this asked for Linux, macOS or
  /// Windows — a leftover of the VP8 path (`337875656`), which had desktop
  /// libraries only. It let exactly the processes through that have no video
  /// engine (the desktop daemon) and shut out the ones that have it (Android,
  /// iOS). Now the question is whether this process has a video engine
  /// factory ([createVideoEngine]); without one, own video is off with the
  /// reason `notSupported`, said once to the participants and once in the
  /// log, and no decoder is opened (its textures could not be shown in this
  /// process anyway).
  ///
  /// **Own video starts OFF** (owner S442 E-22, G-2 a: "Kamera beim
  /// Gruppenanruf aus, bis die Person tippt"). Only the receive side starts
  /// here; the camera opens on the first tap ([toggleGroupVideo]).
  Future<void> _startGroupVideo(GroupCallSession session) async {
    // §17.7: no video start (own or on accepting) above the video limit.
    session.applyVideoCap(GroupCallManager.maxParticipantsVideo);
    if (session.videoSwitchedOff) {
      _log.info('Group video not started: more than '
          '${GroupCallManager.maxParticipantsVideo} participants (§17.7)');
      return;
    }
    if (session.ownSendKey == null) return;
    if (createVideoEngine == null) {
      session.ownVideoAvailable = false;
      _log.info('Group video not available: no video engine in this process '
          '(§17.5) — own video off (notSupported), no decoder opened');
      _announceGroupVideoState(session, false, CallVideoOffReason.notSupported);
      return;
    }
    session.ownVideoAvailable = true;
    _startGroupVideoReceiver(session);
  }

  /// Whether our own video in the running group call is on.
  bool get isGroupVideoSending =>
      groupCallManager.currentGroupCall?.ownVideoSending ?? false;

  /// The user's tap on the video button of the group call (owner S442 E-22,
  /// G-2 a; S399 V-1). The first "on" asks for the camera (Android, §23.2 —
  /// the same request as the 1:1 video call) and opens the engine; later
  /// taps switch capture off and on (`VideoEngine.muted`, the same switch as
  /// the 1:1 [toggleVideoMute]). Every change is told to the participants
  /// once (§17.5).
  ///
  /// A no-op (with a log line) when this process has no video path or the
  /// call is past the video limit — the button is not offered then
  /// (`GroupCallInfo.ownVideoAvailable`).
  Future<void> toggleGroupVideo() async {
    final session = groupCallManager.currentGroupCall;
    if (session == null || session.state != GroupCallState.inCall) {
      _log.debug('toggleGroupVideo: no running group call — no-op');
      return;
    }
    if (!session.ownVideoAvailable ||
        session.videoSwitchedOff ||
        createVideoEngine == null) {
      _log.info('toggleGroupVideo: own video not available in this call '
          '(engine=${createVideoEngine != null}, '
          'switchedOff=${session.videoSwitchedOff}) — no-op');
      return;
    }
    if (session.ownVideoSending) {
      session.ownVideoSending = false;
      try {
        (_groupVideoEngine as dynamic)?.muted = true;
      } catch (e) {
        _log.debug('toggleGroupVideo: mute dispatch failed: $e');
      }
      _log.info('Group video: own video switched off by the user');
      _announceGroupVideoState(
          session, false, CallVideoOffReason.userDisabled);
      onStateChanged?.call();
      return;
    }
    if (_groupVideoEngine == null) {
      await _requestCameraForVideoCall();
      // The call may have ended or grown past the limit while the
      // permission dialog stood open.
      if (!identical(groupCallManager.currentGroupCall, session) ||
          session.state != GroupCallState.inCall ||
          session.videoSwitchedOff) {
        return;
      }
      final reason = await _startGroupVideoCapture(session);
      if (reason != null) {
        _log.info('Group video: own video did not start (${reason.name})');
        _announceGroupVideoState(session, false, reason);
        onStateChanged?.call();
        return;
      }
    } else {
      try {
        (_groupVideoEngine as dynamic).muted = false;
      } catch (e) {
        _log.debug('toggleGroupVideo: unmute dispatch failed: $e');
        return;
      }
    }
    session.ownVideoSending = true;
    _log.info('Group video: own video switched on by the user');
    _announceGroupVideoState(session, true, CallVideoOffReason.unspecified);
    onStateChanged?.call();
  }

  /// Opens and starts the own group video engine. Returns null when it runs,
  /// otherwise the reason it does not (§17.5, the same reasons as the 1:1
  /// [_failedVideoStart]).
  Future<CallVideoOffReason?> _startGroupVideoCapture(
      GroupCallSession session) async {
    if (session.ownSendKey == null || createVideoEngine == null) {
      return CallVideoOffReason.notSupported;
    }
    final dynamic engine;
    try {
      engine = createVideoEngine!(
        session.ownSendKey!,
        (serializedFrame) =>
            groupCallManager.sendGroupVideoFrame(serializedFrame),
      );
    } catch (e) {
      _log.error('Group video engine start failed: $e');
      _groupVideoEngine = null;
      return CallVideoOffReason.startFailed;
    }
    _groupVideoEngine = engine;
    _hookGroupSurfaceGone(session, engine);
    // The factory no longer starts the engine (S399, O-3) — the caller
    // does, here as in `_startVideoEngine`.
    final bool ok;
    try {
      ok = (await (engine as dynamic).start()) == true;
    } catch (e) {
      _log.error('Group video engine start threw: $e');
      if (identical(_groupVideoEngine, engine)) _groupVideoEngine = null;
      return CallVideoOffReason.startFailed;
    }
    if (!ok) {
      if (identical(_groupVideoEngine, engine)) _groupVideoEngine = null;
      try {
        (engine as dynamic).stop();
      } catch (_) {}
      return _startFailureReason(engine);
    }
    return null;
  }

  /// The group counterpart of [_hookSurfaceGone] (S461 V-1): the window
  /// carrying our group video was closed — own video off with
  /// `userDisabled`, told to the participants once; the next tap on the
  /// button in a new window opens the camera again ([toggleGroupVideo]).
  void _hookGroupSurfaceGone(GroupCallSession session, dynamic engine) {
    try {
      (engine as dynamic).onSurfaceGone = () {
        if (!identical(_groupVideoEngine, engine)) return;
        _groupVideoEngine = null;
        if (!identical(groupCallManager.currentGroupCall, session) ||
            session.state != GroupCallState.inCall) {
          return;
        }
        if (session.ownVideoSending) {
          session.ownVideoSending = false;
          _log.info('Group video: the window carrying own video is gone '
              '(userDisabled) — the voice continues');
          _announceGroupVideoState(
              session, false, CallVideoOffReason.userDisabled);
        }
        onStateChanged?.call();
      };
    } catch (_) {
      // An in-process engine: there is no window apart from this process.
    }
  }

  void _startGroupVideoReceiver(GroupCallSession session) {
    if (session.ownSendKey == null) return;
    // A rejoin starts the side again; the old sessions go first.
    _groupVideoReceiver?.dispose();
    _groupVideoReceiver = createGroupVideoReceiver?.call() ??
        GroupVideoReceiver(profileDir: _ctx.profileDir);
    session.peerSendKeys
        .forEach((hex, k) => _groupVideoReceiver!.setPeerSendKey(hex, k.key));
    _groupVideoReceiver!.onPeerTexture = (senderHex, textureId) {
      onGroupVideoTexture?.call(senderHex, textureId);
    };
    // A peer's decoder that has lost its keyframe cannot recover on its own —
    // asking the sender is signalling, which the video ABI deliberately does
    // not do. Until S442 this went to the OWN 1:1 engine (S399 V-5); now it
    // goes to the sender of that picture.
    _groupVideoReceiver!.onKeyframeNeeded = sendGroupKeyframeRequest;
  }

  /// Asks [senderHex] for a fresh keyframe of its group video (S399 V-5):
  /// a participant who joins mid-stream, or whose keyframe arrived
  /// incomplete, otherwise waits for the sender's next periodic keyframe.
  ///
  /// One request per sender and gap ([KeyframeRequestGate], keyed by call
  /// AND sender — senders key independently). The same signal and way as the
  /// 1:1 [sendKeyframeRequest] (§17.2) to a participant this device may hold
  /// a media pair with; to a fellow member that is no contact — whose
  /// picture comes through a broker (§17.7) — over the group pair, naming the
  /// group of the call (S442, owner E-24 "GV-1 a"; the receiver admits it
  /// only from a participant of its running call there,
  /// `CleonaService._groupPairRunningCallAdmits`).
  void sendGroupKeyframeRequest(String senderHex) {
    final session = groupCallManager.currentGroupCall;
    if (session == null || session.state != GroupCallState.inCall) return;
    // E-28 "GV-2' a": also a contact without call consent, over the contact
    // way — the request carries nothing call consent guards (§17.3).
    final overGroupPair = _reachedOverGroupPair(senderHex);
    if (!_keyframeRequests.allow(
        '${session.callIdHex}/$senderHex', DateTime.now())) {
      return;
    }
    _ctx
        .sendToUser(
          recipientUserId: hexToBytes(senderHex),
          messageType: proto.MessageType.MT_CALL_KEYFRAME_REQUEST,
          payload: Uint8List(0),
          groupId: overGroupPair ? hexToBytes(session.groupIdHex) : null,
        )
        .catchError((Object e, StackTrace st) {
      _log.error('CALL_KEYFRAME_REQUEST (group) threw (detached): $e\n$st');
      return false;
    });
  }

  /// An incoming `CALL_KEYFRAME_REQUEST` (§17.2). From a joined participant
  /// of the running group call it asks for a keyframe of OUR group video —
  /// forced only while we send one. Anything else is the 1:1 request, as
  /// before S442.
  void handleKeyframeRequest(HarvestEvent event) {
    final group = groupCallManager.currentGroupCall;
    if (group != null && group.state == GroupCallState.inCall) {
      final senderHex = bytesToHex(Uint8List.fromList(event.senderUserId));
      if (group.participants[senderHex]?.state == ParticipantState.joined) {
        if (group.ownVideoSending) {
          try {
            (_groupVideoEngine as dynamic)?.forceKeyframe();
          } catch (_) {}
        }
        return;
      }
    }
    onKeyframeRequested?.call();
  }

  void _applyScreenSharePreset(ScreenSharePreset? preset) {
    final engine = _groupVideoEngine;
    if (engine == null) return;

    try {
      if (preset != null) {
        (engine as dynamic).reconfigureForScreenShare(
            preset.width, preset.height, preset.fps, preset.bitrateKbps);
      } else {
        (engine as dynamic).restoreCameraDefaults();
      }
    } catch (e) {
      _log.debug('Screen share reconfigure skipped (engine has no support): $e');
    }
  }

  void _stopGroupVideo() {
    try {
      (_groupVideoEngine as dynamic)?.stop();
    } catch (_) {}
    _groupVideoEngine = null;
    _groupVideoReceiver?.dispose();
    _groupVideoReceiver = null;
    _groupOwnVideoAnnounced = null;
    final session = groupCallManager.currentGroupCall;
    if (session != null) session.ownVideoSending = false;
  }

  // ── Voice Session (1:1) ───────────────────────────────────────────

  /// How long the capture side may deliver nothing before this device sends
  /// silence in its place.
  ///
  /// Five frame intervals of 20 ms. A shorter gap is scheduling jitter of the
  /// 5 ms tick against the device clock, which the peer's jitter buffer
  /// absorbs; filling it would insert frames into live speech. A longer gap
  /// is a capture side that is not delivering — and §17.4 ends a session
  /// after 10 s without valid media frames, so a device that is alive must
  /// not fall silent on the wire.
  static const Duration kCaptureStallThreshold = Duration(milliseconds: 100);

  /// How many captured frames one tick takes at most (S469 WT-1).
  ///
  /// A frame comes every 20 ms, a tick every 5 ms (about 15 ms on Windows):
  /// normally a tick finds one frame or none. After a pause of the event loop
  /// the platform layer holds a backlog; one frame per tick let it stand as
  /// extra delay for half a second on Windows. Four frames are 80 ms of
  /// speech: the 8 frames a Windows or Linux device buffers are out with the
  /// second tick, and one tick's work stays at four encodings. How much old
  /// speech can go out at all is bounded by the platform's buffer, which
  /// drops what is older — the peer's playback buffer holds 8 frames too.
  static const int kMaxCaptureFramesPerTick = 4;

  /// The interval of the silence frames: the 20 ms of §17.1 (50 frames/s).
  static const Duration kSilenceFrameInterval = Duration(milliseconds: 20);

  /// The format silence is encoded in. No device is involved, so there is
  /// no platform format to ask (I3/I4 bind what a DEVICE reported); 48 kHz
  /// is Opus' own rate, and under the constant-bitrate cap of §17.1 the
  /// frame is 70 B at every rate — the peer decodes it at its own.
  static const VoiceFormat _silenceFormat = VoiceFormat(
    sampleRate: 48000,
    channels: 1,
    frameSamples: 960,
    frameBytes: 1920,
  );

  /// Runs from the start of the voice tick to its end; the time base of the
  /// stall detection and of the silence cadence. Monotonic — a step of the
  /// wall clock must not produce or suppress frames.
  Stopwatch? _voiceClock;
  int _lastCaptureUs = 0;
  int _nextSilenceUs = 0;
  VoiceCodec? _silenceCodec;
  Uint8List? _silencePcm;
  bool _silenceFailureLogged = false;

  // Counters of the voice cadence for the media summary at the end of a
  // 1:1 call ([_logCallMediaSummary]). Measurement only: they read the
  // stopwatch the tick already reads and change no behaviour, no timer, no
  // network traffic (S462 AVM 33.A02 NOT PROVEN — were the voice frames
  // missing at the receiver never sent, or lost after sending?).
  int _cadenceTicks = 0;
  int _cadencePrevTickUs = 0;
  int _cadenceMissedTicks = 0;
  int _cadenceGapsOver20Ms = 0;
  int _cadenceWorstGapUs = 0;
  int _captureFramesSent = 0;
  int _silenceFramesSent = 0;
  int _voiceFramesRefused = 0;

  /// Where the summary's rates start: the moment the voice device was open
  /// (S469 WT-4), with the counters as they stood then. Opening it takes
  /// about a second on Windows and as long as the permission dialog stands on
  /// Android; counting that time made every rate too low. Null while no
  /// device opened — the rates then cover the whole voice cadence.
  ({
    int us,
    int voiceSent,
    int voiceReceived,
    int videoSent,
    int videoReceived
  })? _summaryStart;

  Future<void> _startVoiceSession(CallSession session) async {
    if (session.sharedSecret == null) return;
    // THE SEND CADENCE STARTS WITH THE CALL, NOT WITH THE CAPTURE DEVICE.
    // A device in a call always sends voice frames on cadence; when it
    // cannot capture — no microphone permission (or its dialog still open),
    // no voice session, a capture side that delivers nothing or is lost — it
    // sends silence, exactly what a muted microphone sends (I6). Otherwise
    // the peer's §17.4 loss rule would end a call whose other side is alive.
    _voiceClock = Stopwatch()..start();
    _lastCaptureUs = 0;
    _nextSilenceUs = 0;
    _silenceFailureLogged = false;
    _cadenceTicks = 0;
    _cadencePrevTickUs = 0;
    _cadenceMissedTicks = 0;
    _cadenceGapsOver20Ms = 0;
    _cadenceWorstGapUs = 0;
    _captureFramesSent = 0;
    _silenceFramesSent = 0;
    _voiceFramesRefused = 0;
    _summaryStart = null;
    _captureTimer?.cancel();
    _captureTimer = Timer.periodic(const Duration(milliseconds: 5), (_) {
      _captureAndSend(session);
    });

    if (Platform.isAndroid) {
      final granted = await AudioPermissions.requestRecordAudio();
      if (!granted) {
        _log.warn('RECORD_AUDIO permission denied — sending silence, the '
            'peer does not hear this side');
        return;
      }
    }
    if (Platform.isAndroid) {
      await ForegroundServiceControl.promoteForCall();
    }
    // The call may have ended while the permission dialog stood open; a
    // voice session opened now would have nobody to close it.
    if (session.state == CallState.ended) return;
    try {
      final lib = VoiceNativeLibrary.platform();
      final voiceSession = VoiceSession.open(library: lib);
      final format = voiceSession.format;
      // A "mute" tapped before the session existed holds (I6: mute never
      // tears a stream down, so setting it before start() is the same path).
      if (_micMuted) voiceSession.micMuted = true;

      _voiceSession = voiceSession;
      _voiceReportLogger = VoiceReportLogger(
          profileDir: _ctx.profileDir, callId: session.callIdHex);
      _captureCodec = VoiceCodec.fromFormat(format);
      _playbackCodec = VoiceCodec.fromFormat(format);
      _captureBuf = Int16List(format.frameSamples);
      _jitterBuffer = JitterBuffer(bufferDepth: 2, maxBufferSize: 6);

      onSetCallAudioModeAndroid?.call(true);
      voiceSession.start();
      _summaryStart = (
        us: _voiceClock?.elapsedMicroseconds ?? 0,
        voiceSent: session.framesSent,
        voiceReceived: session.framesReceived,
        videoSent: session.videoFramesSent,
        videoReceived: session.videoFramesReceived,
      );

      // S367: RoutePolicy (architecture §10.4) had no caller — it computed
      // decisions nobody applied. Constructed right after start() so the
      // dispatcher's initial RoutePolicy reads the route set the session is
      // actually live with, not a pre-start snapshot.
      final dispatcher = VoiceEventDispatcher.forSession(voiceSession);
      _voiceEventDispatcher = dispatcher;

      // §10.4 "Session behaviour" (V1.10, S367): proximity monitoring must
      // track the active route "at call start and after every RoutePolicy
      // decision" (session_behaviour_channel.dart) — the initial state has
      // no RoutePolicy decision to hang off of, so it is set explicitly here.
      onSetProximityMonitoring
          ?.call(shouldMonitorProximity(dispatcher.routePolicy.activeRoute));
      dispatcher.onRouteDecision = (decision) =>
          onSetProximityMonitoring?.call(shouldMonitorProximity(decision.route));
      dispatcher.onSessionBehaviourAction = (action) =>
          onCallInterruptionChanged?.call(dispatcher.sessionBehaviour.isInterrupted);

      // Claim OS audio-session priority (AudioFocus/AVAudioSession) for the
      // call — best-effort, never load-bearing (see onRequestAudioFocus'
      // field doc): a call must connect and carry audio even where no
      // platform bridge is wired (daemon, Linux, Windows).
      unawaited(onRequestAudioFocus?.call());

      _log.info('Voice session started (rate=${format.sampleRate}, '
          'channels=${format.channels}, frame=${format.frameSamples})');
    } catch (e) {
      // The call stands and the tick keeps running: this device sends
      // silence and names its state ([CallSession.captureUnavailable]).
      _log.error('Voice session start failed: $e — sending silence, the '
          'peer does not hear this side');
      _closeVoiceBackend();
    }
  }

  /// One tick of the voice cadence: the captured frames that are ready — one
  /// in the normal case, up to [kMaxCaptureFramesPerTick] after the event loop
  /// paused — or silence when the capture side has delivered nothing for
  /// [kCaptureStallThreshold].
  void _captureAndSend(CallSession session) {
    final clock = _voiceClock;
    if (clock == null) return;
    _countCadenceTick(clock.elapsedMicroseconds);
    final vs = _voiceSession;
    if (vs == null) {
      _sendSilenceIfDue(session, clock.elapsedMicroseconds);
      return;
    }

    // S367: drains VoiceSession.pollEvent() and applies RoutePolicy's route
    // switches — see VoiceEventDispatcher's file doc for why this belongs on
    // the existing capture tick rather than a new timer (I5). A backend
    // rejecting a route switch (VoiceSessionException) must not take the
    // capture tick down with it — the call keeps running on whatever route
    // was already active.
    try {
      _voiceEventDispatcher?.pump(vs);
    } catch (e) {
      _log.debug('Voice event dispatch failed: $e');
    }

    for (var i = 0; i < kMaxCaptureFramesPerTick; i++) {
      final status = vs.readCaptureFrameInto(_captureBuf!, timeoutMs: 0);
      if (status != VoiceCaptureStatus.frame) {
        // `timeout` between two frames is the normal case; `timeout` for
        // longer than the threshold, or `closed` (capture device lost), is a
        // capture side that does not deliver. After a frame of this tick the
        // threshold has just begun anew, so nothing is sent then.
        _sendSilenceIfDue(session, clock.elapsedMicroseconds);
        return;
      }
      _lastCaptureUs = clock.elapsedMicroseconds;
      _setCaptureUnavailable(session, false);
      _encodeAndSendCapture(session);
      // Both calls reach code outside this method; if the call ended there,
      // the voice session is closed and must not be read again.
      if (!identical(_voiceSession, vs)) return;
    }
  }

  /// Encodes the frame in [_captureBuf] and hands it to Layer D.
  void _encodeAndSendCapture(CallSession session) {
    try {
      final pcmBytes = _captureBuf!.buffer.asUint8List(
          _captureBuf!.offsetInBytes, _captureBuf!.lengthInBytes);
      final opusData = _captureCodec!.encode(pcmBytes);

      // RAW OPUS FRAME. §17.1 calculates the voice class exactly like this: "70 B
      // of payload per frame" plus 43 B D overhead — "cookie 8 + nonce 12 +
      // AEAD tag 16 + inner header 7 (`kind ‖ seq ‖ len`)" — gives 113 B
      // unpadded. The class has measured 176 B with 133 B
      // payload since 06.09.2026 (160/117 on 05.09., before that 128/85) — the measured
      // worst Opus frame of 91-95 B thus fits completely,
      // which did not hold at 85 B.
      //
      // Until the CUT an OWN layer stood here: `seq(4) ‖ nonce(12) ‖
      // AES-GCM(opus)` under the same key. It is duplicated with the
      // D-frame — whose AEAD runs under exactly this
      // `call_key`, and whose inner header carries exactly this
      // sequence number. Recalculated, it cost 32 B: 70 + 32 = 102 B against
      // the then 85 B capacity — the voice class would NEVER have
      // held, and the frame would have been discarded as `tooLarge` on every recording.
      // With 133 B it would fit arithmetically today; it
      // stays removed nonetheless, because it is duplicated and not because it
      // was too large.
      _captureFramesSent++;
      _sendAudioFrame(session, opusData);
    } catch (e) {
      _log.debug('Capture encode/encrypt failed: $e');
    }
  }

  /// Counts one tick of the 5 ms voice cadence for the media summary: the
  /// gap to the previous tick says how many 5 ms ticks the event loop did
  /// not run (a stall), how often a whole 20 ms voice frame interval passed
  /// without a tick, and the worst gap. Two subtractions per tick.
  void _countCadenceTick(int nowUs) {
    if (_cadenceTicks > 0) {
      final gapUs = nowUs - _cadencePrevTickUs;
      if (gapUs >= 10000) _cadenceMissedTicks += gapUs ~/ 5000 - 1;
      if (gapUs > 20000) _cadenceGapsOver20Ms++;
      if (gapUs > _cadenceWorstGapUs) _cadenceWorstGapUs = gapUs;
    }
    _cadenceTicks++;
    _cadencePrevTickUs = nowUs;
  }

  /// One INFO line per 1:1 call at its end, on every platform into the
  /// profile's log (Android: the identity log): how long the voice cadence
  /// ran, how many voice frames this side handed to Layer D (captured and
  /// silence, and how many Layer D refused), how many it received, the
  /// video frames both ways, and how the 5 ms cadence kept time. It decides
  /// whether a receiver that counted fewer than 50 voice frames/s got
  /// fewer because they were never sent (sent rate below 50/s, missed
  /// ticks) or because they were lost after sending (sent rate ≈ 50/s).
  ///
  /// The counts are those of the whole call. Duration and rates start with
  /// the open voice device ([_summaryStart]); how long opening took stands
  /// beside them. No peer, no content.
  void _logCallMediaSummary(CallSession session, Stopwatch? clock) {
    if (clock == null) return;
    final start = _summaryStart;
    final seconds = (clock.elapsedMicroseconds - (start?.us ?? 0)) / 1e6;
    String perSecond(int n, int? before) =>
        seconds > 0 ? ((n - (before ?? 0)) / seconds).toStringAsFixed(1) : '-';
    final opening = start == null
        ? 'voice device never open'
        : 'voice device open after ${(start.us / 1e6).toStringAsFixed(2)} s';
    final id = session.callIdHex;
    _log.info('Call media summary: call=${id.length > 8 ? id.substring(0, 8) : id}… '
        'duration ${seconds.toStringAsFixed(1)} s ($opening), '
        'voice sent ${session.framesSent} '
        '(${perSecond(session.framesSent, start?.voiceSent)}/s; '
        'captured $_captureFramesSent, silence $_silenceFramesSent, '
        'refused by Layer D $_voiceFramesRefused), '
        'voice received ${session.framesReceived} '
        '(${perSecond(session.framesReceived, start?.voiceReceived)}/s), '
        'video sent ${session.videoFramesSent} '
        '(${perSecond(session.videoFramesSent, start?.videoSent)}/s), '
        'video received ${session.videoFramesReceived} '
        '(${perSecond(session.videoFramesReceived, start?.videoReceived)}/s), '
        'cadence ticks $_cadenceTicks, missed 5 ms ticks $_cadenceMissedTicks, '
        'gaps over 20 ms $_cadenceGapsOver20Ms, '
        'worst gap ${(_cadenceWorstGapUs / 1000).toStringAsFixed(1)} ms');
  }

  /// Sends one silence frame when the capture side has stalled and the
  /// 20 ms cadence is due. The frame is Opus-encoded zeroed PCM — the same
  /// kind, the same size class and the same cadence as a muted microphone
  /// (§17.1; no new frame kind, no new size).
  void _sendSilenceIfDue(CallSession session, int nowUs) {
    if (nowUs - _lastCaptureUs < kCaptureStallThreshold.inMicroseconds) return;
    if (!session.captureUnavailable) {
      _setCaptureUnavailable(session, true);
      _nextSilenceUs = nowUs;
    }
    if (nowUs < _nextSilenceUs) return;
    _nextSilenceUs += kSilenceFrameInterval.inMicroseconds;
    // No burst after a stalled event loop: missed frames are not made up.
    if (_nextSilenceUs < nowUs) {
      _nextSilenceUs = nowUs + kSilenceFrameInterval.inMicroseconds;
    }
    try {
      final codec = _silenceCodec ??= VoiceCodec.fromFormat(_silenceFormat);
      final pcm = _silencePcm ??= Uint8List(_silenceFormat.frameBytes);
      final frame = codec.encode(pcm);
      _silenceFramesSent++;
      _sendAudioFrame(session, frame);
    } catch (e) {
      if (!_silenceFailureLogged) {
        _silenceFailureLogged = true;
        _log.error('Silence frame could not be encoded: $e — this side '
            'sends no voice frames, the peer will end the call after 10 s '
            '(§17.4)');
      }
    }
  }

  void _setCaptureUnavailable(CallSession session, bool unavailable) {
    if (session.captureUnavailable == unavailable) return;
    session.captureUnavailable = unavailable;
    _log.info(unavailable
        ? 'Capture unavailable — sending silence on cadence'
        : 'Capture delivers again — sending the microphone');
    onStateChanged?.call();
  }

  /// Closes the OS voice session and what hangs on it. The voice tick is
  /// NOT stopped here: without a voice session it sends silence.
  void _closeVoiceBackend() {
    _writeVoiceReport();
    try {
      _voiceSession?.stop();
      _voiceSession?.close();
    } catch (e) {
      _log.warn('VoiceSession stop/close threw (swallowed): $e');
    }

    _voiceSession = null;
    _voiceEventDispatcher = null;
    _captureCodec?.dispose();
    _captureCodec = null;
    _playbackCodec?.dispose();
    _playbackCodec = null;
    _captureBuf = null;
    _jitterBuffer = null;
  }

  /// The verification report of the voice session that is about to close
  /// (§17.5, ABI I11: "logged exactly once per call"): one line into the
  /// profile's log, read at the END of the session — the under-/overrun
  /// counters run since `open()` and say nothing before — and before
  /// `stop()`, while the routes are still the ones the call ran on. The line
  /// names the call id, the backend, the format, the effect states, the
  /// routes and the counters; no peer, no content.
  ///
  /// Never load-bearing: a report that cannot be read or written must not
  /// keep the session from closing.
  void _writeVoiceReport() {
    final vs = _voiceSession;
    final logger = _voiceReportLogger;
    _voiceReportLogger = null;
    if (vs == null || logger == null) return;
    try {
      logger.logOnce(vs.getReport());
    } catch (e) {
      _log.warn('Voice verification report could not be written: $e');
    }
  }

  void _stopVoiceSession(CallSession session) {
    _captureTimer?.cancel();
    _captureTimer = null;
    _logCallMediaSummary(session, _voiceClock);
    _voiceClock = null;
    _micMuted = false;

    _closeVoiceBackend();
    _silenceCodec?.dispose();
    _silenceCodec = null;
    _silencePcm = null;

    onResetCallAudioModeAndroid?.call();
    // §10.4 "Session behaviour" (S367): release what onRequestAudioFocus
    // claimed. Never from an interruption handler (see that field's doc) —
    // only here, at hangup, mirroring SessionBehaviourChannel.abandonAudioFocus's
    // own contract. Proximity monitoring is switched off with the same call
    // a platform bridge already exposes for "disabled".
    unawaited(onAbandonAudioFocus?.call());
    onSetProximityMonitoring?.call(false);
    if (Platform.isAndroid) {
      ForegroundServiceControl.demoteAfterCall();
    }
  }

  // ── Video Engine (1:1) ────────────────────────────────────────────

  /// Starts the 1:1 video pipeline for a video call once it reaches
  /// [CallState.inCall] (mirrors [_startVoiceSession], called from the same
  /// `onCallAccepted` hook so both caller-on-answer and callee-on-accept
  /// wire up identically). No-op for audio-only calls or when no video
  /// engine factory has been injected (daemon builds without a
  /// Flutter context, or platforms where camera capture is out of scope).
  Future<void> _startVideoEngine(CallSession session) async {
    if (!session.isVideo) return;
    if (session.sharedSecret == null) return;
    if (createVideoEngine == null) {
      _log.debug('Video call requested but no video engine factory wired '
          '— continuing audio-only');
      onVideoUnavailable?.call('Video not available (no video engine)');
      // §17.5: the peer expects a picture in a video call; without a reason
      // it would see the avatar and could not tell why. This process has no
      // video path at all (a probe or headless node without a factory; the
      // desktop daemon has the relay's since S461 V-1) — the reason is
      // known and is named (S399, owner C8), not `unspecified`.
      _ownVideoUnavailable(session, CallVideoOffReason.notSupported);
      return;
    }
    final dynamic engine;
    try {
      engine = createVideoEngine!(
        session.sharedSecret!,
        (serializedFrame) => _sendVideoFrame(session, serializedFrame),
      );
    } catch (e) {
      _log.error('Video engine start failed — continuing audio-only: $e');
      _videoEngine = null;
      onVideoUnavailable?.call('Video not available (codec error)');
      // The factory threw while building the engine — the device has a
      // video path (a factory exists), this attempt failed.
      _ownVideoUnavailable(session, CallVideoOffReason.startFailed);
      return;
    }
    _videoEngine = engine;
    try {
      (engine as dynamic).onKeyframeNeeded = sendKeyframeRequest;
    } catch (_) {}
    _hookRateShutdown(session, engine);
    _hookSurfaceGone(session, engine);
    // THE SERVICE STARTS THE ENGINE, NOT THE FACTORY (S399, O-3). Until then
    // `main.dart::_createVideoEngine` called `engine.start()` itself, and
    // because `VideoEngine.start()` contains no `await` it ran to its end
    // INSIDE the factory — a `VideoOpenRateUnachievable` fired
    // `onVideoShutdown` before the hook above existed, and the peer never
    // learned why there was no picture. Started here, the hook is in place.
    final bool ok;
    try {
      ok = (await (engine as dynamic).start()) == true;
    } catch (e) {
      _log.error('Video engine start threw — continuing audio-only: $e');
      _failedVideoStart(session, engine);
      return;
    }
    if (!ok) _failedVideoStart(session, engine);
  }

  /// The engine did not come up. If the rate control already said why
  /// (`bandwidthInsufficient` from the open), that stays the reason — a
  /// second, vaguer one after it would overwrite the better one.
  ///
  /// Otherwise the reason is the one the engine names in `startFailure`
  /// (S399, owner C8): no video path on this device -> `notSupported`,
  /// anything else -> `startFailed`. An engine that names nothing (or throws
  /// out of `start()`) still failed to start — `startFailed`, never
  /// `unspecified`: the sender does know that much.
  void _failedVideoStart(CallSession session, dynamic engine) {
    if (!identical(_videoEngine, engine)) return;
    final announced = _ownVideoAnnounced;
    final reason = announced != null && !announced.sending
        ? announced.reason
        : _startFailureReason(engine);
    _log.info('own video did not start in call '
        '${session.callIdHex.substring(0, 8)} (${reason.name}) '
        '— continuing audio-only');
    _videoEngine = null;
    _videoPaused = true;
    if (_ownVideoAnnounced == null) {
      _ownVideoState(session, false, reason);
    }
    onStateChanged?.call();
  }

  /// `dynamic` like the other engine members: `video_engine.dart` is not
  /// imported here, and a test double may lack the field.
  static CallVideoOffReason _startFailureReason(dynamic engine) {
    Object? failure;
    try {
      failure = (engine as dynamic).startFailure;
    } catch (_) {}
    return failure == VideoStartFailure.unsupported
        ? CallVideoOffReason.notSupported
        : CallVideoOffReason.startFailed;
  }

  /// No video path at all in this video call: our own video is off (so the
  /// own button says so, O-4) and the peer is told once.
  void _ownVideoUnavailable(CallSession session, CallVideoOffReason reason) {
    _videoPaused = true;
    _ownVideoState(session, false, reason);
  }

  /// §17.5: "only once no preset fits anymore does the video stream end —
  /// with a reason in `CALL_MEDIA_STATE`, not silently."
  ///
  /// CHAINED, not replaced: the factory in `main.dart` already set
  /// `onVideoShutdown` (it clears the remote texture), and that must keep
  /// running. `dynamic` for the same reason as `onKeyframeNeeded` above:
  /// `video_engine.dart` is not imported here.
  void _hookRateShutdown(CallSession session, dynamic engine) {
    try {
      final dynamic previous = (engine as dynamic).onVideoShutdown;
      (engine as dynamic).onVideoShutdown = (dynamic reason, dynamic detail) {
        if (previous != null) {
          try {
            previous(reason, detail);
          } catch (e) {
            _log.warn('onVideoShutdown (factory) threw: $e');
          }
        }
        // Only for the engine and the call it belongs to — a late tick of a
        // stopped engine must not report on the next call.
        final call = callManager.currentCall;
        if (!identical(_videoEngine, engine) ||
            call == null ||
            call.callIdHex != session.callIdHex ||
            call.state != CallState.inCall) {
          return;
        }
        _log.info('own video ended by the rate control: $detail');
        // O-4: the engine muted itself; the own state follows, so the own
        // "Video" button shows "off" and ONE tap switches it on again
        // (before: two taps, the first announcing a `userDisabled` nobody
        // chose).
        _videoPaused = true;
        _ownVideoState(
            session, false, CallVideoOffReason.bandwidthInsufficient);
        onStateChanged?.call();
      };
    } catch (e) {
      _log.debug('onVideoShutdown hook not available on this engine: $e');
    }
  }

  /// The window that carried this engine is gone (S461 V-1, N-1). Only the
  /// desktop daemon's stand-in fires `onSurfaceGone`
  /// (`ipc_video_relay.dart`); an in-process engine has no such member —
  /// `dynamic`, and the missing setter is caught.
  ///
  /// Closing the window is an act of the user, so the reason is
  /// `userDisabled` — no new wire value. The voice runs on in the daemon
  /// (§17.5: the video ends with a reason, the call does not). A tap on
  /// "Video" in a window opened later starts it again ([toggleVideoMute]).
  void _hookSurfaceGone(CallSession session, dynamic engine) {
    try {
      (engine as dynamic).onSurfaceGone = () {
        if (!identical(_videoEngine, engine)) return;
        _videoEngine = null;
        _videoPaused = true;
        final call = callManager.currentCall;
        if (call == null ||
            call.callIdHex != session.callIdHex ||
            call.state != CallState.inCall) {
          return;
        }
        _log.info('own video ended: the window carrying it is gone '
            '(userDisabled) — the voice continues');
        _ownVideoState(session, false, CallVideoOffReason.userDisabled);
        onStateChanged?.call();
      };
    } catch (_) {
      // An in-process engine: there is no window apart from this process.
    }
  }

  /// Starts own video again after the window that carried it was closed
  /// (S461 V-1): the user's tap on "Video" in the new window.
  Future<void> _restartVideoEngine(CallSession call) async {
    _log.info('own video: starting again on the user\'s tap');
    await _startVideoEngine(call);
    if (_videoEngine == null ||
        !identical(callManager.currentCall, call) ||
        call.state != CallState.inCall) {
      return;
    }
    _videoPaused = false;
    _ownVideoState(call, true, CallVideoOffReason.unspecified);
    onStateChanged?.call();
  }

  void _stopVideoEngine() {
    try {
      (_videoEngine as dynamic)?.stop();
    } catch (e) {
      _log.warn('VideoEngine stop threw (swallowed): $e');
    }
    _videoEngine = null;
    _videoPaused = false;
    _ownVideoAnnounced = null;
    _videoReassembler = null;
    _videoReassemblyCall = null;
  }

  /// Whether our own video is off: paused by the user, ended by the rate
  /// control, or never started in this video call (S399, O-4).
  bool get isVideoMuted => _videoPaused;

  /// Pause/resume outgoing video capture+send. No-op (with a debug log) if
  /// no video engine is active for the current call (audio-only call, or
  /// video failed to start on a platform without capture/codec support) —
  /// and then the state does NOT flip either: a button saying "Video" while
  /// nothing can be sent would be the claim §17.5 exists to avoid.
  void toggleVideoMute() {
    final engine = _videoEngine;
    if (engine == null) {
      // The window that carried own video was closed (userDisabled, S461
      // V-1); this tap comes from a window opened since — start again.
      final call = callManager.currentCall;
      if (call != null &&
          call.state == CallState.inCall &&
          call.isVideo &&
          createVideoEngine != null &&
          _ownVideoAnnounced?.reason == CallVideoOffReason.userDisabled) {
        unawaited(_restartVideoEngine(call));
        return;
      }
      _log.debug('toggleVideoMute: no active video engine — no-op');
      return;
    }
    _videoPaused = !_videoPaused;
    try {
      (engine as dynamic).muted = _videoPaused;
    } catch (e) {
      _log.debug('toggleVideoMute dispatch failed: $e');
      return;
    }
    // §17.5: tell the peer — "video off" by choice, or on again.
    final call = callManager.currentCall;
    if (call != null && call.state == CallState.inCall && call.isVideo) {
      _ownVideoState(call, !_videoPaused, CallVideoOffReason.userDisabled);
    }
  }

  /// Switch capture camera (Android front/back). Returns false (with a
  /// debug log) on platforms without a camera-switch hook — Linux's gray
  /// isolate-capture and iOS's not-yet-implemented capture both degrade
  /// this way rather than crashing.
  Future<bool> switchCamera() async {
    final engine = _videoEngine;
    if (engine == null) {
      _log.debug('switchCamera: no active video engine — no-op');
      return false;
    }
    try {
      return await (engine as dynamic).switchCamera() as bool? ?? false;
    } catch (e) {
      _log.debug('switchCamera dispatch failed: $e');
      return false;
    }
  }

  /// The one place where a 1:1 media frame leaves the service
  /// (§17.1).
  ///
  /// **Plane D, and nothing else.** Until the CUT a case distinction stood here:
  /// if a `peerDeviceId` was present, the frame went
  /// device-addressed via the V3 transport, otherwise via
  /// `ServiceContext.sendToUser`. Both branches have fallen, and the
  /// second is the more important loss: on the V4.1 line —
  /// where `peerDeviceId` is ALWAYS `null` according to §14.2 — it would have put every single one of the
  /// 50 voice frames per second into the cover stream. With `m x R`
  /// control frames per store and a drain of one cell every 8 s
  /// (B-13) that would not have been a call, but a clogging of the
  /// delivery layer. §17.1 says it directly: "Media does **not** run in
  /// delivery cells."
  ///
  /// [payload] goes in as PLAINTEXT. The encryption is the AEAD
  /// of the D-frame under the `call_key` (§17.1: "AES-256-GCM under
  /// `call_key` … the AEAD under `call_key` provides per-frame
  /// authenticity"), and the sequence number is the inner `seq` of the frame.
  /// Keeping both twice costs 30 B per frame. Against the then
  /// 85 B that burst the class; since 06.09.2026 it carries 133 B and
  /// it would "only" be waste. The reason for leaving it out is
  /// the duplication, not the size.
  ///
  /// Returns whether Plane D accepted the frame — the video path counts a
  /// frame as sent only when all its fragments were accepted (S399).
  bool sendLiveMediaFrame({
    required CallSession session,
    required proto.MessageType messageType,
    required Uint8List payload,
  }) {
    if (session.state == CallState.ended) return false;
    final failure = callTransport.sendMedia(
      peerHex: session.peerNodeIdHex,
      kind: messageType == proto.MessageType.MT_CALL_VIDEO
          ? DFrameKind.video
          : DFrameKind.voice,
      payload: payload,
    );
    if (failure == null) {
      // S368 task 2: the only place where this node has provably pushed
      // something up in a 1:1 call. Counted is the
      // wire length of the size class (§17.1: 176 B voice, 1200 B
      // stream), not the payload — a 12 B Opus frame costs the same
      // 176 B as a full one, and counting the payload would let the
      // measured upload collapse in every speech pause. The number stands
      // here only in the comment; counted is `frameClass.wireSize`.
      uploadProbe.recordSent(
        (messageType == proto.MessageType.MT_CALL_VIDEO
                ? DFrameKind.video
                : DFrameKind.voice)
            .frameClass
            .wireSize,
      );
      return true;
    }
    // 50 frames/s: a log line per frame would itself be the damage.
    // Reported is the FIRST failure per call, loudly, with reason.
    if (!session.mediaFailureLogged) {
      session.mediaFailureLogged = true;
      _log.error('Layer D: ${messageType.name} to '
          '${session.peerNodeIdHex.substring(0, 8)} not deliverable '
          '(${failure.name}) — ${callTransport.mediaUnavailableReason ?? "—"}'
          '. Further frames of this call are silently discarded.');
    }
    return false;
  }

  void _sendAudioFrame(CallSession session, Uint8List opusFrame) {
    session.framesSent++;
    final sent = sendLiveMediaFrame(
      session: session,
      messageType: proto.MessageType.MT_CALL_AUDIO,
      payload: opusFrame,
    );
    if (!sent) _voiceFramesRefused++;
  }

  /// Is [senderDeviceId] the device of the peer of a running
  /// call?
  ///
  /// **On the V4.1 line ALWAYS `false`, and that is right.** The path
  /// this gate protected was the V3 fast path for media from
  /// a cell; §17.1 carries media exclusively via plane D, and
  /// there the admission is a different one: "a valid AEAD under `call_key`
  /// plus a session cookie … Whoever does not have the `call_key` from
  /// signaling does not exist for the socket" (§17.4). `peerDeviceId` is
  /// moreover always `null` according to §14.2 (B-32).
  ///
  /// The method stays because `cleona_service_receive.dart:54` calls it.
  /// It returns `false` instead of being left out — a gate that lets nothing
  /// through is not a hole.
  bool isLiveMediaSender(Uint8List senderDeviceId) {
    final call = callManager.currentCall;
    if (call != null &&
        call.state == CallState.inCall &&
        call.peerDeviceId != null &&
        bytesToHex(call.peerDeviceId!) == bytesToHex(senderDeviceId)) {
      return true;
    }
    return false;
  }

  /// True iff [senderUserId] is the expected peer identity for the
  /// currently active call — the second half of the live-media fast-path
  /// admission check (Architecture §10.3), applied by the caller AFTER
  /// the plaintext inner has been parsed off the wire (defence in depth:
  /// device match alone is not sufficient, the claimed user must also
  /// match).
  bool isKnownCallPeerUserId(Uint8List senderUserId) {
    final call = callManager.currentCall;
    if (call != null &&
        call.state == CallState.inCall &&
        call.peerNodeIdHex == bytesToHex(senderUserId)) {
      return true;
    }
    final group = groupCallManager.currentGroupCall;
    if (group != null && group.state == GroupCallState.inCall) {
      final p = group.participants[bytesToHex(senderUserId)];
      if (p != null && p.state == ParticipantState.joined) return true;
    }
    return false;
  }

  /// Logs once per call when the receive-side live-media fast path
  /// (Architecture §10.3) starts admitting inbound frames without the
  /// per-recipient KEM. Called from [CleonaService]'s fast path on first
  /// acceptance — never per-frame (audio alone runs at ~50 frames/sec).
  void logLiveMediaFastPathOnce(Uint8List senderDeviceId) {
    final call = callManager.currentCall;
    if (call != null &&
        call.state == CallState.inCall &&
        call.peerDeviceId != null &&
        bytesToHex(call.peerDeviceId!) == bytesToHex(senderDeviceId)) {
      if (!call.liveMediaFastPathLogged) {
        call.liveMediaFastPathLogged = true;
        _log.info('live-media fast path active for '
            '${call.peerNodeIdHex.substring(0, 8)}');
      }
      return;
    }
    final group = groupCallManager.currentGroupCall;
    if (group != null &&
        group.state == GroupCallState.inCall &&
        !group.liveMediaFastPathLogged) {
      group.liveMediaFastPathLogged = true;
      _log.info('live-media fast path active for group call '
          '${group.callIdHex.substring(0, 8)}');
    }
  }

  /// Same choke-point for 1:1 video frames — routed through
  /// [sendLiveMediaFrame] (plain inner under the call key, §10.3 /
  /// Appendix B.2) so audio and video share one envelope implementation.
  /// Called from [VideoEngine.onVideoFrame] via the injected
  /// [createVideoEngine] factory.
  ///
  /// **Split to the class, counted only when sent** (§17.1, S399). A frame
  /// larger than one D frame carries (1157 B, `DFrameClass.payloadCapacity`)
  /// goes out as fragments ([splitVideoFrame]); the receiver puts them back
  /// together in [_videoReassemblerFor]. `videoFramesSent` counts a frame
  /// only when EVERY fragment was accepted — until S399 it counted every
  /// frame the engine produced, including the ones Plane D refused as
  /// `tooLarge`, and so claimed video that never left the device. When one
  /// fragment is refused, the rest of that frame is not sent either: the
  /// receiver could not use it.
  void _sendVideoFrame(CallSession session, Uint8List videoFrame) {
    // A peer that said its device has no video path decodes nothing: no
    // frame goes to it (CLAUDE.md rule 5, S449 E-6; see
    // [peerVideoPathChanged]).
    if (peerHasNoVideoPath(session.callIdHex, session.peerNodeIdHex)) return;
    final fragments = splitVideoFrame(
        videoFrame, DFrameKind.video.frameClass.payloadCapacity);
    if (fragments.isEmpty) {
      if (!session.mediaFailureLogged) {
        session.mediaFailureLogged = true;
        _log.error('Layer D: video frame of ${videoFrame.length} B needs more '
            'than $kVideoMaxFragments fragments — not sent. Further '
            'failures of this call are silently discarded.');
      }
      return;
    }
    for (final fragment in fragments) {
      final sent = sendLiveMediaFrame(
        session: session,
        messageType: proto.MessageType.MT_CALL_VIDEO,
        payload: fragment,
      );
      if (!sent) return;
    }
    session.videoFramesSent++;
  }

  // ── Peers without a video path (§17.5, S449 E-6) ──────────────────

  /// Per callIdHex: the peers whose last `CALL_MEDIA_STATE` in that call
  /// said `notSupported` — their device has no video path at all, so it
  /// has no decoder either (`CallVideoOffReason.notSupported`).
  ///
  /// Owner S449 E-6: no video to devices that report `notSupported`.
  /// Frames to such a peer would be 150–800 kbit/s
  /// nobody decodes (CLAUDE.md rule 5). What stops is only the frames TO that
  /// peer: our own capture, encoder and announced state stay as they are —
  /// in a group call another participant may still take our video, and in
  /// both cases the peer can say something else later. No other reason
  /// stops anything: "switched off", "bandwidth" or "start failed" describe
  /// the peer's own sending, not whether it can show a picture.
  final Map<String, Set<String>> _peersWithoutVideoPath = {};

  /// Whether [peerHex] said in [callIdHex] that its device has no video
  /// path. Read on every video frame (1:1 [_sendVideoFrame], group
  /// [GroupCallManager.peerHasNoVideoPath]).
  bool peerHasNoVideoPath(String callIdHex, String peerHex) =>
      _peersWithoutVideoPath[callIdHex]?.contains(peerHex) ?? false;

  /// The peer's last `CALL_MEDIA_STATE` changed whether it has a video path
  /// (`CleonaService.handleCallMediaState`). Event-driven only — no timer,
  /// no message of our own.
  ///
  /// When a peer that had none has one again, our next frame must be a
  /// keyframe: everything since was not sent, so a delta frame would find
  /// no reference at its decoder. The same forcing a `CALL_KEYFRAME_REQUEST`
  /// triggers ([onKeyframeRequested], [handleKeyframeRequest]).
  void peerVideoPathChanged(String callIdHex, String peerHex,
      {required bool noVideoPath}) {
    final short = peerHex.length >= 8 ? peerHex.substring(0, 8) : peerHex;
    final call = callIdHex.length >= 8 ? callIdHex.substring(0, 8) : callIdHex;
    if (noVideoPath) {
      if ((_peersWithoutVideoPath[callIdHex] ??= <String>{}).add(peerHex)) {
        _log.info('Video to $short in call $call stops: the peer has no '
            'video path (notSupported, §17.5)');
      }
      return;
    }
    final peers = _peersWithoutVideoPath[callIdHex];
    if (peers == null || !peers.remove(peerHex)) return;
    if (peers.isEmpty) _peersWithoutVideoPath.remove(callIdHex);
    _log.info('Video to $short in call $call resumes: the peer no longer '
        'reports notSupported — next frame a keyframe');
    final one = callManager.currentCall;
    if (one != null && one.callIdHex == callIdHex) {
      try {
        (_videoEngine as dynamic)?.forceKeyframe();
      } catch (_) {}
    }
    final group = groupCallManager.currentGroupCall;
    if (group != null && group.callIdHex == callIdHex && group.ownVideoSending) {
      try {
        (_groupVideoEngine as dynamic)?.forceKeyframe();
      } catch (_) {}
    }
  }

  /// The call ended: what its peers said about their video path goes with
  /// it.
  void forgetPeersWithoutVideoPath(String callIdHex) =>
      _peersWithoutVideoPath.remove(callIdHex);

  /// The reassembly of the peer's video in the running 1:1 call (§17.1).
  ///
  /// One per call, keyed by the [CallSession] object, dropped in
  /// [_stopVideoEngine]. Exists even when this device has no video engine:
  /// `videoFramesReceived` counts whole frames, and so does the
  /// [onVideoFrameReceived] tap.
  VideoFrameReassembler _videoReassemblerFor(CallSession call) {
    final current = _videoReassembler;
    if (current != null && identical(_videoReassemblyCall, call)) {
      return current;
    }
    final fresh = VideoFrameReassembler()
      // A keyframe that did not arrive whole: ask for a new one, the same
      // request the engine sends when its decoder cannot start (§17.5).
      // No resend of the lost fragments — live media is never re-requested.
      ..onKeyframeLost = sendKeyframeRequest;
    _videoReassembler = fresh;
    _videoReassemblyCall = call;
    return fresh;
  }

  /// One keyframe request per call and gap (§17.2, S422 R-16a — see
  /// [KeyframeRequestGate]).
  final KeyframeRequestGate _keyframeRequests = KeyframeRequestGate();

  void sendKeyframeRequest() {
    final session = callManager.currentCall;
    if (session == null || session.state != CallState.inCall) return;
    if (!_keyframeRequests.allow(session.callIdHex, DateTime.now())) return;
    // DETACHED, BUT OBSERVED: the same class as in
    // `CleonaService._detachedSend`. `sendToUser` is `async` and therefore
    // NEVER throws synchronously — every throw lands in this discarded
    // `Future` and from there in the zone of `service_daemon.dart`
    // (~L424), which answers everything outside its survival list with `exit(99)`.
    // An undeliverable keyframe request must not kill a
    // daemon.
    _ctx
        .sendToUser(
          recipientUserId: hexToBytes(session.peerNodeIdHex),
          messageType: proto.MessageType.MT_CALL_KEYFRAME_REQUEST,
          payload: Uint8List(0),
        )
        .catchError((Object e, StackTrace st) {
      _log.error('CALL_KEYFRAME_REQUEST threw (detached): $e\n$st');
      return false;
    });
  }

  // ── V3 Handlers ─────────────────────────────────────────────────

  // ── §10.4 / erratum E5: version gate on CALL_INVITE ────────────────

  /// Wire reason code sent in [proto.CallReject.reason] when an invite is
  /// refused by the version gate.
  ///
  /// A stable code, not a sentence: `call_service.dart` is daemon-safe and
  /// must not import `dart:ui`, so it cannot localise — and localising on
  /// the sender would ship the CALLEE's language to the CALLER. The UI maps
  /// this code onto the i18n key `call_rejected_incompatible_version`,
  /// which carries all 34 locales.
  static const String rejectReasonIncompatibleVersion =
      'incompatible_version';

  /// The OWN version as `major * 1000 + minor`, derived from the
  /// only source in the tree.
  ///
  /// **Derived, not typed in** — and that is the core of the S368 fix.
  /// `CleonaService.kCurrentAppVersion` is the one place where the version
  /// stands (`pubspec.yaml` holds the same value, `scripts/preflight.sh`
  /// check 1 holds both against each other). A handwritten number next to it is
  /// exactly the path by which the 3002 got into the wrong place.
  ///
  /// Encoding as described in `app_payloads.proto`: 3.1.x -> 3001,
  /// 3.2.0 -> 3002, 4.0.0 -> 4000, 4.1.0 -> 4001. The patch digit is
  /// deliberately NOT included: 4.1.0 and 4.1.1 are the same line and must
  /// be able to phone each other.
  /// No own calculation: `kAppMajorMinor` from `app_version.dart` IS the
  /// derived number. A second derivation here would again be a second
  /// source.
  static int get ownAppMajorMinor => kAppMajorMinor;

  /// Does a peer that advertises [callerAppMajorMinor] speak THE SAME
  /// line?
  ///
  /// ── WHY EQUALITY STANDS HERE AND NO LONGER `>=` (S368) ──────────
  ///
  /// Until S368 the rule was `callerAppMajorMinor >= 3002`. Both have
  /// fallen, and for two different reasons:
  ///
  /// **The number.** 3002 was the smallest accepted version, decided
  /// by the owner on 2026-07-30 (formerly `BUILD_REQUEST_V1.12.md`, today
  /// `BUGFIX_CURRENT.md AV-V1.12`, "decision of the project owner"), when
  /// 3.2.x was the current line. The decision
  /// has not been bypassed, but has **become moot**: it governed
  /// which OLDER peer may still take part, and older peers
  /// no longer exist on this line (owner, 05.09.2026: "V3 no longer exists in
  /// V4.1 and there is no backward compatibility or
  /// migration!", "No interoperability with a V3 node").
  ///
  /// **The form.** `>=` was built for a world in which there are older AND
  /// newer peers. It has a defect that
  /// `media_format_version.dart:19` itself names: a state with a
  /// concreted-in lower bound "thus takes every future version"
  /// unchecked. A 4.1 node with `>= 4001` would thus accept a
  /// 5.0 node about whose voice stack it knows nothing —
  /// the same error one generation later.
  ///
  /// (Here it said "before its removal". This file is NOT removed:
  /// the deletion from P-2 was measured against the branch point and has been
  /// reverted, because `call_manager.dart` has wired it on the target state since
  /// S367.)
  ///
  /// Hence equality: **V4.1 talks to V4.1.** The patch digit is not contained in
  /// the encoding, 4.1.0 and 4.1.9 are the same value.
  ///
  /// **Price, named:** a future 4.2 can no longer call a 4.1,
  /// and vice versa. That is intended — two lines that do not
  /// know each other —, but it means that a version jump needs both sides
  /// at the same time. Whoever wants to loosen that changes it here and nowhere
  /// else.
  ///
  /// `0` — the proto3 default value of a missing field — thus
  /// also falls through, and without a special case.
  static bool isCompatibleCallerVersion(int callerAppMajorMinor) =>
      callerAppMajorMinor == ownAppMajorMinor;

  /// Refuse an invite from an incompatible build.
  ///
  /// Mirrors [CallManager.rejectCall]'s wire signal, but deliberately does
  /// not go through it: no [CallSession] is ever created for this invite, so
  /// there is nothing to tear down, and `rejectCall` would no-op on a null
  /// `_currentCall`. Local teardown first, wire signal best-effort second —
  /// same ordering as the rest of the call teardown paths.
  void _rejectIncompatibleCallInvite(proto.CallInvite invite, HarvestEvent event) {
    final senderHex = bytesToHex(Uint8List.fromList(event.senderUserId));
    _log.warn('CALL_INVITE rejected — incompatible caller version '
        '${invite.callerAppMajorMinor} (need == $ownAppMajorMinor) '
        'from ${senderHex.substring(0, 8)} (§10.4 / E5)');

    // Surface it locally too. The callee gets no ringtone and no call entry,
    // so without this the refusal would be invisible on THIS device as well
    // — the same silent failure, just on the other end.
    onIncompatibleCallRejected?.call(
        senderHex, invite.callerAppMajorMinor, rejectReasonIncompatibleVersion);

    try {
      final reject = proto.CallReject()
        ..callId = invite.callId
        ..reason = rejectReasonIncompatibleVersion;
      // A-1 (S352): this `try` is synchronous — it catches an error while
      // building `reject` (which practically never occurs here), but NEVER a
      // throw from `sendToUser`, because `async` functions never throw synchronously.
      // `.catchError` on the `Future` itself is the only place that reaches the
      // actual error channel.
      _ctx
          .sendToUser(
            recipientUserId: Uint8List.fromList(event.senderUserId),
            messageType: proto.MessageType.MT_CALL_REJECT,
            payload: reject.writeToBuffer(),
            skipL3: true,
          )
          .catchError((Object e, StackTrace st) {
        _log.error(
            'Incompatible-version reject signal threw (detached): $e\n$st');
        return false;
      });
    } catch (e) {
      _log.warn('Incompatible-version reject signal failed to send: $e');
    }
  }

  /// §17.2 "A signal that arrives late": "The callee's device counts on its
  /// own clock, from its own arrival time: an `INVITE` opened more than 10 s
  /// after it arrived does not ring and is dropped. The caller's claimed
  /// send time decides nothing (§22.5.3)."
  static const Duration inviteOpenLimit = Duration(seconds: 10);

  void handleCallInvite(HarvestEvent event) {
    // The age is measured from THIS device's arrival time
    // (`harvestedAt`, observed by the delivery layer, §22.5.3) — never from
    // the sender's claimed send time. Until S407-CALLNORM this read
    // `claimedSentAt` with a 60 s limit ("S&F ghost prevention" from the
    // time INVITEs were collected from post boxes): a caller's wrong clock
    // decided whether a call rang, and a parked INVITE could ring up to
    // 60 s after its arrival.
    final age = DateTime.now().difference(event.harvestedAt);
    if (age > inviteOpenLimit) {
      _log.info('CALL_INVITE opened ${age.inSeconds}s after its arrival '
          'from ${bytesToHex(Uint8List.fromList(event.senderUserId)).substring(0, 8)} '
          '— does not ring, dropped (§17.2)');
      return;
    }
    proto.CallInvite invite;
    try {
      invite = proto.CallInvite.fromBuffer(event.payload);
    } catch (e) {
      _log.warn('CALL_INVITE V3: payload parse failed: $e');
      return;
    }
    // §17 principle, RL-7, D-69: a 1:1 call rings only for an accepted
    // contact whose "allow calls" is on. Otherwise nothing rings and nothing
    // goes back — no RING_ACK, no REJECT: the caller ends at its `reaching`
    // limit with "not reachable" (§17.2: 10 s, `CallManager.
    // reachingTimeoutSec`), as for a device that was not reached, and the
    // switch is told to nobody. Checked before the
    // version gate, whose REJECT would answer too. The group call has its
    // own admission (§17.7, `GroupCallManager`).
    if (!invite.isGroupCall) {
      final callerHex = bytesToHex(Uint8List.fromList(event.senderUserId));
      if (!callsAllowedWith(_ctx.contacts, callerHex)) {
        _log.info('CALL_INVITE from ${callerHex.substring(0, 8)} does not '
            'ring — no contact with calls allowed (§17, RL-7)');
        return;
      }
    }
    // §10.4 / Erratum E5 — version gate. A call between an old and a new
    // voice stack must be rejected EXPLICITLY, with a reason the user can
    // see: "never allowed to fail silently, which would reproduce exactly
    // the field symptoms this rewrite removes". Checked before anything
    // rings, so an incompatible caller never produces a call the callee
    // could pick up into silence.
    if (!isCompatibleCallerVersion(invite.callerAppMajorMinor)) {
      _rejectIncompatibleCallInvite(invite, event);
      return;
    }
    // A-4: the handler reports whether this INVITE created a NEW ringing call.
    // Previously it was `void` and everything below ran
    // unconditionally — also for the repetition of the same INVITE (the
    // sender repeats every 3 s) and for a call we are just refusing because of
    // busy.
    final ringing = invite.isGroupCall
        ? groupCallManager.handleGroupCallInvite(event)
        : callManager.handleCallInvite(event);
    if (!ringing) return;

    notificationSound.startRingtone();
    notificationSound.vibrate(VibrationType.call);
    if (Platform.isAndroid) {
      final senderHex = bytesToHex(Uint8List.fromList(event.senderUserId));
      final contact = _ctx.contacts[senderHex];
      final callerName = contact?.displayName ?? senderHex.substring(0, 8);
      // The `return` above stands deliberately BEFORE this block, not only before the
      // ringtone: on the busy path `currentCall` is the EXISTING
      // call, the telecom notification was thus posted with the callId of the
      // running conversation and the name of the refused caller.
      final callId = callManager.currentCall?.callIdHex ?? '';
      onPostCallNotificationAndroid?.call(callerName, callId);
    }
  }

  /// Whether [event] names a group although no group call runs here.
  ///
  /// A call signal that names a group in its frame is a signal of a call in
  /// that group (§17.2, §16.2.2) — the group call sends every signal with its
  /// group, and only with a group can one come over a group pair from a
  /// fellow member who is not a contact (§15.7). It never touches the 1:1
  /// call: without a running group call it is dropped before it could stop a
  /// ringtone or end a call by an equal `callId`.
  bool _groupSignalWithoutGroupCall(HarvestEvent event) {
    if (event.groupId == null || groupCallManager.currentGroupCall != null) {
      return false;
    }
    _log.debug('${event.type.name} names a group, no group call runs — '
        'dropped (§16.2.2)');
    return true;
  }

  void handleCallAnswer(HarvestEvent event) {
    if (_groupSignalWithoutGroupCall(event)) return;
    onCancelCallNotificationAndroid?.call();
    try { notificationSound.stopRingtone(); } catch (_) {}
    try { notificationSound.stopRingback(); } catch (_) {}
    try { notificationSound.playConnected(); } catch (_) {}
    if (groupCallManager.currentGroupCall != null) {
      groupCallManager.handleGroupCallAnswer(event);
    } else {
      callManager.handleCallAnswer(event);
    }
  }

  void handleCallReject(HarvestEvent event) {
    if (_groupSignalWithoutGroupCall(event)) return;
    onCancelCallNotificationAndroid?.call();
    try { notificationSound.stopRingtone(); } catch (_) {}
    try { notificationSound.stopRingback(); } catch (_) {}
    if (groupCallManager.currentGroupCall != null) {
      groupCallManager.handleGroupCallReject(event);
    } else {
      callManager.handleCallReject(event);
    }
  }

  /// CANCEL_OTHERS (§17.2) — the caller's arbitration.
  ///
  /// **Deliberately WITHOUT the `onCancelCallNotificationAndroid` / `stopRingtone` /
  /// `stopRingback` prelude of the three neighbours.** The reason is the
  /// difference that justifies the own message type at all:
  /// a refusal ends the call for the whole identity, an
  /// arbitration spares exactly one device. The cell reaches via the
  /// tag of the identity ALSO the device that has just picked up (§14.2)
  /// — on it this entry point must clear nothing.
  ///
  /// The clearing on the LOSING devices is not lost: there
  /// [CallManager] fires `onCallEnded`, and the callback further up in
  /// this file stops ringtone, voice/video and the
  /// Android notification. The path via the callback is the right one,
  /// because only the manager knows whether this device has won or lost.
  /// RING_ACK (§17.2) — "it really is ringing at theirs".
  ///
  /// Like [handleCallCancelOthers] deliberately WITHOUT the
  /// `stopRingtone`/`stopRingback` prelude of the refusal neighbours: here
  /// nothing is ended, here something begins. The ringback tone runs via
  /// [CallManager.onRemoteRinging], so that it only starts the first time.
  void handleCallRingAck(HarvestEvent event) {
    // A RING_ACK of a group call this device started (§17.2, S407-GAMUTE
    // H-1) — the running one or the last it ended; every other one is the
    // 1:1 path's.
    if (groupCallManager.handleGroupCallRingAck(event)) return;
    if (_groupSignalWithoutGroupCall(event)) return;
    callManager.handleCallRingAck(event);
  }

  void handleCallCancelOthers(HarvestEvent event) {
    if (_groupSignalWithoutGroupCall(event)) return;
    if (groupCallManager.currentGroupCall != null) {
      groupCallManager.handleGroupCallCancelOthers(event);
    } else {
      callManager.handleCallCancelOthers(event);
    }
  }

  void handleCallHangup(HarvestEvent event) {
    if (_groupSignalWithoutGroupCall(event)) return;
    onCancelCallNotificationAndroid?.call();
    try { notificationSound.stopRingtone(); } catch (_) {}
    try { notificationSound.stopRingback(); } catch (_) {}
    if (groupCallManager.currentGroupCall != null) {
      groupCallManager.handleGroupCallHangup(event);
    } else {
      callManager.handleCallHangup(event);
    }
  }

  void handleIceCandidate(HarvestEvent event) {
    _log.debug('ICE_CANDIDATE V3: not wired yet — drop');
  }

  void handleCallRejoin(HarvestEvent event) {
    groupCallManager.handleCallRejoin(event);
  }

  /// **Media via the DELIVERY LAYER — that does not exist in V4.1.**
  ///
  /// Same justification as with [handleCallVideo]. Until the CUT
  /// the counterpart of the old send path stood here: `seq(4) ‖ nonce(12) ‖
  /// AES-GCM(opus)` from a cell. §17.1 puts both into the D-frame —
  /// `seq` into the inner header, the encryption into the AEAD under the
  /// `call_key` — and the delivery layer no longer carries media.
  void handleCallAudio(HarvestEvent event) {
    _log.warn('CALL_AUDIO received via the delivery layer — V4.1 carries '
        'media exclusively via Layer D (§17.1); discarded');
  }

  void _drainPlayback() {
    final vs = _voiceSession;
    final codec = _playbackCodec;
    if (vs == null || codec == null) return;

    for (var frame = _jitterBuffer?.pop();
        frame != null;
        frame = _jitterBuffer?.pop()) {
      try {
        final pcmBytes = codec.decode(frame.data);
        final pcm16 = Int16List.view(
            pcmBytes.buffer, pcmBytes.offsetInBytes, pcmBytes.length ~/ 2);
        vs.writePlaybackFrame(pcm16);
      } catch (e) {
        _log.debug('Audio decode/playback failed: $e');
      }
    }
  }

  /// A video frame into the display and into decoding.
  ///
  /// Extracted so that the plane D path (`onMediaFrame`) and the old
  /// delivery path ([handleCallVideo]) have the same body and do not
  /// drift apart.
  void _feedVideoFrame(Uint8List payload) {
    onVideoFrameReceived?.call(payload);
    try {
      (_videoEngine as dynamic)?.processReceivedFrame(payload);
    } catch (e) {
      _log.debug('Video frame decode dispatch failed: $e');
    }
  }

  /// **Media via the DELIVERY LAYER — that does not exist in V4.1.**
  ///
  /// §17.1: media run via plane D, "media does **not** run in
  /// delivery cells". This entry point stays because
  /// `cleona_service_receive.dart` calls it for the message type;
  /// but it no longer accepts anything. A frame that arrives here comes
  /// from a sender that does not send according to §17 — and that should be
  /// seen, not silently processed.
  void handleCallVideo(HarvestEvent event) {
    _log.warn('CALL_VIDEO received via the delivery layer — V4.1 carries '
        'media exclusively via Layer D (§17.1); discarded');
  }

  /// **Group media via the DELIVERY LAYER — that does not exist in V4.1.**
  ///
  /// The same situation as with [handleCallVideo] next to it, and until S369 the
  /// opposite stood here: the place unpacked a `GroupCallAudio` and
  /// fed the mixer. That was the ONLY path on which group sound ever
  /// reached playback — and §17.1 excludes it ("media does **not**
  /// run in delivery cells"). The path via plane D has been wired since S369
  /// (`GroupCallManager.onGroupMediaBody`); this one no longer accepts anything.
  ///
  /// `GroupCallAudio` is moreover no longer produced — the send path
  /// has packed according to `group_media_frame.dart` since S369. A parser for a
  /// format nobody writes any more would be backward compatibility, and
  /// that does not exist on this line.
  void handleCallGroupAudio(HarvestEvent event) {
    _log.warn('CALL_GROUP_AUDIO received via the delivery layer — V4.1 '
        'carries media exclusively via Layer D (§17.1); discarded');
  }

  /// See [handleCallGroupAudio] — same reasoning, same consequence.
  void handleCallGroupVideo(HarvestEvent event) {
    _log.warn('CALL_GROUP_VIDEO received via the delivery layer — V4.1 '
        'carries media exclusively via Layer D (§17.1); discarded');
  }

  void handleCallGroupLeave(HarvestEvent event) {
    groupCallManager.handleGroupCallLeave(event);
  }

  // S368: `handleCallGroupKeyRotateV3` is removed — see the justification
  // above `handleGroupCallSenderKey` in `group_call_manager.dart`.

  void handleCallRttPing(HarvestEvent event) {
    groupCallManager.handleCallRttPing(event);
  }

  void handleCallRttPong(HarvestEvent event) {
    groupCallManager.handleCallRttPong(event);
  }

  void handleCallTreeUpdate(HarvestEvent event) {
    groupCallManager.handleCallTreeUpdate(event);
  }

  // ── §10.5 In-Call Collaboration ─────────────────────────────────────

  void handleWhiteboardStroke(HarvestEvent event) {
    groupCallManager.handleWhiteboardStroke(event);
  }

  void handleWhiteboardPage(HarvestEvent event) {
    groupCallManager.handleWhiteboardPage(event);
  }

  void handleFileExchange(HarvestEvent event) {
    groupCallManager.handleFileExchange(event);
  }

  void handleClipboardExchange(HarvestEvent event) {
    groupCallManager.handleClipboardExchange(event);
  }

  void handleScreenShareFrame(HarvestEvent event) {
    groupCallManager.handleScreenShare(event);
  }

  void handleCallChat(HarvestEvent event) {
    groupCallManager.handleCallChat(event);
  }

  void handleRemoteControlInput(HarvestEvent event) {
    // Remote control not yet implemented (§10.5.4 planned)
  }
}
