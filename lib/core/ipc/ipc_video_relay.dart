/// Video in a desktop call — the daemon's half of the frame way between the
/// window process and the daemon (S461 V-1, Weg a of S449 E-6; norm text
/// N-1, owner S461 E-20).
///
/// ## Why the picture is not made in the daemon
///
/// Camera, hardware codec and the Flutter texture the remote picture is drawn
/// into belong to the window process: only it has a Flutter engine to
/// register a texture with, and on macOS only the app holds the camera right
/// (`macos/Runner/Daemon.entitlements`). The daemon keeps the call, the
/// network and the state (§22.1) and passes the frames through. The engine's
/// encryption stays where it is (`VideoEngine`, AES-256-GCM under the call
/// key): the daemon hands the session key of the running call over the
/// sealed IPC connection (§22.1, `ipc_channel.dart`), which is a key in the
/// memory of a call, not key storage (§22.2).
///
/// ## The two stand-ins
///
/// [RemoteVideoEngine] has exactly the members `CallService` reaches through
/// `dynamic` on an engine (`video_engine.dart`, "Dynamic dispatch surface"),
/// so `CallService` does not know which one it holds. [RemoteGroupVideoReceiver]
/// implements [GroupVideoInput]. Both forward every call as an event to the
/// one window that registered as the video host, and take what the window
/// sends back ([IpcVideoRelay.fromHost]).
///
/// ## Without a window
///
/// No window registered: [RemoteVideoEngine.start] answers `false` with
/// [VideoStartFailure.unsupported] — the peer sees `notSupported`, exactly
/// what a device without a video path says. A window that goes away during
/// the call ends the own video with `onSurfaceGone`, which the call service
/// turns into `userDisabled` (closing the window is the user's act); the
/// voice runs on in the daemon.
///
/// ## No traffic of its own
///
/// Nothing here runs on a clock. Every message answers a frame, a tap or a
/// call event; a call without video sends nothing over this way (rule 5).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/calls/group_video_receiver.dart'
    show GroupVideoInput;
import 'package:cleona/core/calls/video_pipeline.dart' show VideoStartFailure;
import 'package:cleona/core/calls/video_fragments.dart'
    show kVideoMaxFragments;
import 'package:cleona/core/calls/video_rate_control.dart'
    show VideoRateShutdownReason;
import 'package:cleona/core/link_io/d_frame.dart' show DFrameKind;
import 'package:cleona/core/log/clogger.dart';

/// The message names of the frame way — one place for both sides
/// (`ipc_video_host.dart` is the window's half).
abstract final class VideoRelayWire {
  // Daemon -> window: events, written to the video host only.
  static const open = 'video_open';
  static const frameIn = 'video_frame_in';
  static const keyframe = 'video_keyframe';
  static const mute = 'video_mute';
  static const key = 'video_key';
  static const loss = 'video_loss';
  static const screenShare = 'video_screen_share';
  static const cameraDefaults = 'video_camera_defaults';
  static const close = 'video_close';
  static const rxOpen = 'video_rx_open';
  static const rxKey = 'video_rx_key';
  static const rxFragment = 'video_rx_fragment';
  static const rxRemove = 'video_rx_remove';
  static const rxClose = 'video_rx_close';

  /// Every event above: the IPC client hands them to its video host before
  /// any identity filter (a call of another identity is still this window's
  /// picture).
  static const Set<String> toHost = {
    open, frameIn, keyframe, mute, key, loss, screenShare, cameraDefaults,
    close, rxOpen, rxKey, rxFragment, rxRemove, rxClose,
  };

  // Window -> daemon: requests. [hostRegister] is answered; the others are
  // sent with id 0 and get no answer — one line per frame is enough.
  static const hostRegister = 'video_host_register';
  static const started = 'video_started';
  static const frameOut = 'video_frame_out';
  static const shutdown = 'video_shutdown';
  static const keyframeNeeded = 'video_keyframe_needed';
  static const rxKeyframeNeeded = 'video_rx_keyframe_needed';

  /// The requests [IpcVideoRelay.fromHost] takes.
  static const Set<String> fromHost = {
    started, frameOut, shutdown, keyframeNeeded, rxKeyframeNeeded,
  };

  /// The largest serialized video frame either side takes (S462): what the
  /// call path can still split ([kVideoMaxFragments] fragments of one video
  /// D frame each, `video_fragments.dart`). A larger frame could not leave
  /// the device anyway; on the frame way it is refused before it is even
  /// decoded, so a broken or hostile peer process cannot make the other one
  /// hold more than this per line.
  static final int maxFrameBytes =
      kVideoMaxFragments * DFrameKind.video.frameClass.payloadCapacity;

  /// The largest group video body (one fragment in one video D frame).
  static final int maxFragmentBytes =
      DFrameKind.video.frameClass.payloadCapacity;

  /// Decodes a base64 field of the frame way, or `null` when it is missing,
  /// no base64, or longer than [maxBytes] (checked on the text first).
  static Uint8List? bytes(Object? v, int maxBytes) {
    if (v is! String) return null;
    // 4 characters per 3 bytes, rounded up to whole quads.
    if (v.length > ((maxBytes + 2) ~/ 3) * 4) return null;
    try {
      final b = base64Decode(v);
      return b.length > maxBytes ? null : b;
    } catch (_) {
      return null;
    }
  }

  /// The call key and a group send key: AES-256 (32 B).
  static const int keyBytes = 32;
}

/// The daemon's frame way to the video host (one per daemon, held by the
/// IPC server, shared by every identity's call service).
class IpcVideoRelay {
  IpcVideoRelay({String? profileDir})
      : _log = CLogger.get('video-relay', profileDir: profileDir);

  final CLogger _log;

  /// Writes one event to the current video host; `false` when there is none
  /// or the write failed. Set by the IPC server.
  bool Function(String event, Map<String, dynamic> data)? sendToHost;

  bool _hostPresent = false;

  /// Whether a window is registered as the video host.
  bool get hostPresent => _hostPresent;

  /// How long [RemoteVideoEngine.start] waits for the window's answer. Opening
  /// a camera and a codec takes well under a second where it works; a
  /// window that does not answer at all must not hold the call's video
  /// state open.
  static const Duration startTimeout = Duration(seconds: 15);

  int _nextSession = 1;
  final Map<int, RemoteVideoEngine> _engines = {};
  final Map<int, RemoteGroupVideoReceiver> _receivers = {};

  /// The engine factory for `CallService.createVideoEngine`.
  dynamic createEngine(Uint8List callKey, void Function(Uint8List) onFrame) =>
      RemoteVideoEngine._(this, _nextSession++, callKey, onFrame);

  /// The receiver factory for `CallService.createGroupVideoReceiver`.
  GroupVideoInput createGroupReceiver() =>
      RemoteGroupVideoReceiver._(this, _nextSession++);

  bool _send(String event, Map<String, dynamic> data) {
    if (!_hostPresent) return false;
    try {
      return sendToHost?.call(event, data) ?? false;
    } catch (e) {
      _log.debug('video relay: write to the window failed: $e');
      return false;
    }
  }

  /// A window registered as the video host. Group receivers that run open
  /// their decoders there (a window opened during a group call shows the
  /// pictures from now on); a 1:1 engine that ended with the old window
  /// stays ended until the user taps "Video" again.
  void hostAttached() {
    _hostPresent = true;
    _log.info('video host attached (${_receivers.length} group receiver(s) '
        're-opened)');
    for (final r in List.of(_receivers.values)) {
      r._replay();
    }
  }

  /// The video host is gone (window closed, connection broken).
  void hostLost() {
    if (!_hostPresent) return;
    _hostPresent = false;
    _log.info('video host lost (${_engines.length} engine(s) end with '
        'userDisabled)');
    for (final e in List.of(_engines.values)) {
      e._surfaceGone();
    }
  }

  /// A request of the window that belongs to the frame way
  /// ([VideoRelayWire.fromHost]).
  void fromHost(String command, Map<String, dynamic> p) {
    final sid = p['sid'];
    if (sid is! int) return;
    switch (command) {
      case VideoRelayWire.started:
        _engines[sid]?._started(
            p['ok'] == true,
            VideoStartFailure.values.asNameMap()[p['failure']]);
      case VideoRelayWire.frameOut:
        final frame =
            VideoRelayWire.bytes(p['frame'], VideoRelayWire.maxFrameBytes);
        if (frame == null) {
          // Missing, no base64 or larger than any frame the call can carry:
          // refused, never handed to the network (S462).
          if (refusedFrames++ % 100 == 0) {
            _log.warn('video session $sid: a frame from the window refused '
                '(missing or > ${VideoRelayWire.maxFrameBytes} B); '
                '$refusedFrames so far');
          }
          return;
        }
        _engines[sid]?._frameOut(frame);
      case VideoRelayWire.shutdown:
        _engines[sid]?._shutdown(
            VideoRateShutdownReason.values.asNameMap()[p['reason']] ??
                VideoRateShutdownReason.bandwidthInsufficient,
            p['detail'] as String? ?? '');
      case VideoRelayWire.keyframeNeeded:
        _engines[sid]?.onKeyframeNeeded?.call();
      case VideoRelayWire.rxKeyframeNeeded:
        final sender = p['sender'];
        if (sender is String) _receivers[sid]?._keyframeNeeded(sender);
    }
  }

  /// Frames from the window refused by [VideoRelayWire.bytes] (S462).
  int refusedFrames = 0;
}

/// The 1:1 / own group video engine as the daemon's call service sees it;
/// the real `VideoEngine` runs in the window process.
class RemoteVideoEngine {
  RemoteVideoEngine._(this._relay, this.sessionId, Uint8List callKey,
      this.onVideoFrame)
      : _key = Uint8List.fromList(callKey);

  final IpcVideoRelay _relay;
  final int sessionId;
  Uint8List _key;

  // ── The members CallService reaches through `dynamic` ──────────────

  void Function(Uint8List serializedVideoFrame)? onVideoFrame;
  void Function()? onKeyframeNeeded;
  void Function()? onCaptureStop;
  void Function(VideoRateShutdownReason reason, String detail)?
      onVideoShutdown;
  void Function(bool ok)? onStarted;

  /// The window carrying this engine is gone (S461 V-1). Only this stand-in
  /// has the member; `CallService._hookSurfaceGone` sets it.
  void Function()? onSurfaceGone;

  VideoStartFailure? startFailure;

  bool _running = false;
  bool _muted = false;
  bool _stopped = false;
  Completer<bool>? _starting;

  bool get isRunning => _running;
  bool get isMuted => _muted;

  /// The remote picture is a texture of the window process; the daemon has
  /// none.
  int? get textureId => null;

  /// The verification report is written by the engine in the window process
  /// (its log, `VideoEngine.stop`).
  Object? get report => null;

  /// The rate control runs in the window; loss reports go there through
  /// [forwardLossReport].
  Object? get estimator => null;

  Future<bool> start() async {
    if (_running) return true;
    _stopped = false;
    startFailure = null;
    _relay._engines[sessionId] = this;
    final starting = Completer<bool>();
    _starting = starting;
    if (!_relay._send(VideoRelayWire.open, {
      'sid': sessionId,
      'key': base64Encode(_key),
      'muted': _muted,
    })) {
      _starting = null;
      _relay._engines.remove(sessionId);
      // No window: this device shows no camera now — the same reason as a
      // device without a video path (§17.5).
      startFailure = VideoStartFailure.unsupported;
      _relay._log.info('video session $sessionId: no window to carry it '
          '(notSupported)');
      onStarted?.call(false);
      return false;
    }
    final ok = await starting.future.timeout(IpcVideoRelay.startTimeout,
        onTimeout: () {
      startFailure = VideoStartFailure.failed;
      _relay._log.warn('video session $sessionId: the window did not answer '
          'within ${IpcVideoRelay.startTimeout.inSeconds} s');
      return false;
    });
    _starting = null;
    if (_stopped) return false;
    _running = ok;
    if (!ok) _relay._engines.remove(sessionId);
    onStarted?.call(ok);
    return ok;
  }

  void _started(bool ok, VideoStartFailure? failure) {
    final starting = _starting;
    if (starting == null || starting.isCompleted) return;
    if (!ok) startFailure = failure ?? VideoStartFailure.failed;
    starting.complete(ok);
  }

  void _frameOut(Uint8List frame) {
    if (!_running || _stopped) return;
    onVideoFrame?.call(frame);
  }

  void _shutdown(VideoRateShutdownReason reason, String detail) {
    // The engine in the window muted itself (rate control) — the state here
    // follows, as `VideoEngine._tickRateControl` does it in-process.
    _muted = true;
    onVideoShutdown?.call(reason, detail);
  }

  void _surfaceGone() {
    final starting = _starting;
    if (starting != null && !starting.isCompleted) {
      startFailure = VideoStartFailure.unsupported;
      starting.complete(false);
    }
    final wasRunning = _running;
    _running = false;
    _relay._engines.remove(sessionId);
    if (wasRunning) {
      try {
        onCaptureStop?.call();
      } catch (_) {}
      onSurfaceGone?.call();
    }
  }

  void stop() {
    if (_stopped) return;
    _stopped = true;
    final wasKnown = _relay._engines.remove(sessionId) != null;
    final starting = _starting;
    if (starting != null && !starting.isCompleted) starting.complete(false);
    if (wasKnown) _relay._send(VideoRelayWire.close, {'sid': sessionId});
    if (_running) {
      _running = false;
      try {
        onCaptureStop?.call();
      } catch (_) {}
    }
  }

  void processReceivedFrame(Uint8List serializedFrame) {
    if (!_running) return;
    _relay._send(VideoRelayWire.frameIn,
        {'sid': sessionId, 'frame': base64Encode(serializedFrame)});
  }

  void forceKeyframe() {
    if (!_running) return;
    _relay._send(VideoRelayWire.keyframe, {'sid': sessionId});
  }

  set muted(bool value) {
    _muted = value;
    if (_running) {
      _relay._send(VideoRelayWire.mute, {'sid': sessionId, 'muted': value});
    }
  }

  /// The camera switch is a tap in the window; the IPC client switches its
  /// own engine (`IpcVideoHost.switchCamera`). The daemon cannot.
  Future<bool> switchCamera() async => false;

  void updateKey(Uint8List newKey) {
    _key = Uint8List.fromList(newKey);
    if (_running) {
      _relay._send(VideoRelayWire.key,
          {'sid': sessionId, 'key': base64Encode(_key)});
    }
  }

  /// A loss report about our frames (§17.1.1) for the rate control in the
  /// window (`CallService._onLossFeedback`).
  void forwardLossReport(int expected, int lost, int? rttMs) {
    if (!_running) return;
    _relay._send(VideoRelayWire.loss, {
      'sid': sessionId,
      'expected': expected,
      'lost': lost,
      'rtt': ?rttMs,
    });
  }

  void reconfigureForScreenShare(
      int width, int height, int fps, int bitrateKbps) {
    if (!_running) return;
    _relay._send(VideoRelayWire.screenShare, {
      'sid': sessionId,
      'width': width,
      'height': height,
      'fps': fps,
      'kbps': bitrateKbps,
    });
  }

  void restoreCameraDefaults() {
    if (!_running) return;
    _relay._send(VideoRelayWire.cameraDefaults, {'sid': sessionId});
  }
}

/// The group video receiver as the daemon's call service sees it; the
/// decoders and their textures live in the window process.
class RemoteGroupVideoReceiver implements GroupVideoInput {
  RemoteGroupVideoReceiver._(this._relay, this.sessionId) {
    _relay._receivers[sessionId] = this;
    _relay._send(VideoRelayWire.rxOpen, {'sid': sessionId});
  }

  final IpcVideoRelay _relay;
  final int sessionId;
  final Map<String, Uint8List> _keys = {};
  bool _disposed = false;

  /// Textures are reported in the window process, straight to its tiles;
  /// nothing crosses back.
  @override
  void Function(String senderHex, int? textureId)? onPeerTexture;

  @override
  void Function(String senderHex)? onKeyframeNeeded;

  void _keyframeNeeded(String senderHex) => onKeyframeNeeded?.call(senderHex);

  /// A window registered after this receiver opened: open it there and hand
  /// it the keys it needs.
  void _replay() {
    if (_disposed) return;
    _relay._send(VideoRelayWire.rxOpen, {'sid': sessionId});
    _keys.forEach((sender, key) => _relay._send(VideoRelayWire.rxKey,
        {'sid': sessionId, 'sender': sender, 'key': base64Encode(key)}));
  }

  @override
  void setPeerSendKey(String senderUserHex, Uint8List key) {
    if (_disposed) return;
    _keys[senderUserHex] = Uint8List.fromList(key);
    _relay._send(VideoRelayWire.rxKey, {
      'sid': sessionId,
      'sender': senderUserHex,
      'key': base64Encode(key),
    });
  }

  @override
  void addFragment(String senderHex, Uint8List body) {
    if (_disposed) return;
    _relay._send(VideoRelayWire.rxFragment, {
      'sid': sessionId,
      'sender': senderHex,
      'body': base64Encode(body),
    });
  }

  @override
  void removePeer(String nodeIdHex) {
    if (_disposed) return;
    _keys.remove(nodeIdHex);
    _relay._send(
        VideoRelayWire.rxRemove, {'sid': sessionId, 'sender': nodeIdHex});
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _keys.clear();
    _relay._receivers.remove(sessionId);
    _relay._send(VideoRelayWire.rxClose, {'sid': sessionId});
  }
}
