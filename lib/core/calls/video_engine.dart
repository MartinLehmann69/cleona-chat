/// V2.3 video engine — the integration layer between [VideoPipeline] (V0.3),
/// [VideoRateController] (V1.17), AES-256-GCM encryption ([SodiumFFI]), and
/// the dynamic-dispatch surface that [CallService] already uses.
///
/// ## What changed (the "replaced" in V2.3's spec entry)
///
/// The superseded file imported `dart:ui`, `vpx_ffi.dart`, ran an Isolate for
/// capture, and did five per-frame pixel conversions on the Dart heap (I420
/// rotation, mirroring, two I420→RGBA conversions, `decodeImageFromPixels`).
/// This file does none of that:
///
///   * **No `dart:ui`** — the daemon can load this file, so desktop video calls
///     are no longer silently audio-only (`main.dart:2163-2171` comment is gone).
///   * **No VpxFFI** — capture, H.264 encode and decode happen inside the
///     platform backend loaded by [VideoPipeline] (V0.3, I10).
///   * **No Isolate for capture** — the native backend runs its own thread;
///     Dart polls [VideoPipeline.readEncoded] with timeout 0 on a Timer.
///   * **No pixel conversions** — [textureId] is an opaque int for a Flutter
///     `Texture` widget; no `ui.Image`, no RGBA, no `decodeImageFromPixels`.
///   * **Adaptive bitrate** — [VideoRateController] replaces the hard-coded
///     `VideoPreset.medium` (`video_engine.dart:268` in the old file).
///
/// ## Dynamic dispatch surface (call_service.dart compatibility)
///
/// [CallService] accesses the engine via `dynamic` — no import, no type.
/// Every public member name the old engine had that call_service.dart touches
/// is preserved:
///
///   [start], [stop], [processReceivedFrame], [forceKeyframe], [muted] (set),
///   [switchCamera], [isRunning], [isMuted], [onVideoFrame], [onKeyframeNeeded],
///   [onCaptureStop], [updateKey].
///
/// New: [textureId], [onVideoShutdown], [report].
///
/// Removed: `onDecodedFrame(ui.Image)`, `onDecodedI420`, `feedExternalFrame`,
/// `onSwitchCameraRequested`, `i420ToRgba`, `rotateI420`,
/// `mirrorI420Horizontal`, `useIsolateCapture`, `preset` — none of these
/// exist on the new engine. Dynamic access from call_service.dart catches
/// NoSuchMethodError silently, so removal is safe.
library;

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:cleona/core/calls/bandwidth_estimator.dart';
import 'package:cleona/core/calls/live_media_frame_budget.dart';
import 'package:cleona/core/calls/video_pipeline.dart';
import 'package:cleona/core/calls/video_preset.dart';
import 'package:cleona/core/calls/video_rate_control.dart';
import 'package:cleona/core/crypto/sodium_ffi.dart';
import 'package:cleona/core/log/clogger.dart';
import 'package:cleona/generated/proto/app_payloads.pb.dart' as proto;

export 'package:cleona/core/calls/video_preset.dart';
export 'package:cleona/core/calls/video_pipeline.dart'
    show
        VideoReport,
        VideoOpenOutcome,
        VideoOpenAccepted,
        VideoOpenRateUnachievable,
        VideoOpenBelowDeviceMinimum,
        VideoLibraryNotAvailable,
        VideoPipelineException;
export 'package:cleona/core/calls/video_rate_control.dart'
    show
        VideoRateShutdownReason,
        VideoRateControlShutdown,
        VideoOpenShutdown,
        videoOpenShutdownFor;

/// The rungs [VideoEngine] opens with, in order: medium first; a higher one
/// only when the device answered the one before with
/// `CLEONA_VIDEO_ERR_BELOW_DEVICE_MINIMUM` (Erratum 8, owner S431 E-15
/// answer 16 a).
const List<(VideoQuality, VideoPreset)> _kOpenRungs = [
  (VideoQuality.medium, VideoPreset.medium),
  (VideoQuality.high, VideoPreset.high),
  (VideoQuality.full, VideoPreset.full),
];

class VideoEngine {
  /// A-5: [profileDir] is the reason why this module ends up in a
  /// log file at all. `CLogger` only writes to a file if it has been given
  /// a `profileDir` (`clogger.dart::_write`) — without it a line reaches
  /// console and crash ring, but **no** log file. The fallback
  /// `CLogger('VideoEngine')` that used to stand here had none, which is
  /// why every line of this module was invisible in the field and finding
  /// A-6 (Android video path never wired) could only be found via the
  /// source code. `VoiceReportLogger` already describes the same error
  /// in the past tense ("the old VideoEngine") — it was never repaired.
  VideoEngine({
    required Uint8List sharedSecret,
    String? profileDir,
    CLogger? log,
  })  : _sharedSecret = Uint8List.fromList(sharedSecret),
        _log = log ?? CLogger.get('video', profileDir: profileDir);

  Uint8List _sharedSecret;
  final CLogger _log;
  SodiumFFI? _sodium;

  VideoPipeline? _pipeline;
  VideoRateController? _rateController;
  Timer? _readTimer;
  Timer? _rateControlTimer;

  bool _running = false;
  bool _muted = false;
  int _seqNum = 0;

  bool _hasSeenKeyframe = false;
  int _consecutiveDecodeFailures = 0;

  // Measurement (S423 U-1, gui-33 33.G14): which check rejects a received
  // frame with ERR_DECODE. The report only counts `decode_failures`; the
  // Android backend raises it from three synchronous checks (no Annex-B
  // start code, keyframe flag vs. bitstream, input queue full) and two
  // asynchronous ones in its decode thread. The frame is classified here by
  // the same rule the Android backend applies (VideoSession.kt
  // `annexBFirstNalType`: NAL type after the LAST 4-byte start code); what
  // passes both checks is "other" (on Android: the input queue was full).
  // Only NAL types, flag and size are logged — no content.
  final Map<String, int> _rejectsByClass = {};
  int _rejectsLogged = 0;
  static const int _kRejectsLogged = 10;

  // Measurement M-1 (S431, 33.G14 L5-33-3, S431-RCA-33G14-CODE.md): which
  // frames the receiver's decoder takes first — the sender's size from
  // `VideoFrame.width/height` against our own negotiated size, and the NAL
  // types. The first 10 accepted frames per session; only size, flag and NAL
  // types, no content. Read only, removed once the cause is proven.
  int _acceptsLogged = 0;
  static const int _kAcceptsLogged = 10;

  // ── Callbacks — same names call_service.dart sets via dynamic dispatch ──

  /// Encrypted+serialized VideoFrame proto, ready for the wire.
  void Function(Uint8List serializedVideoFrame)? onVideoFrame;

  /// Peer needs a keyframe (stream desync, mid-call join).
  void Function()? onKeyframeNeeded;

  /// Capture stopped (cleanup hook for platform layer).
  void Function()? onCaptureStop;

  /// Video shut down due to insufficient bandwidth (Erratum E1).
  /// [reason] maps 1:1 to `CallVideoOffReason.bandwidthInsufficient` (V1.12).
  void Function(VideoRateShutdownReason reason, String detail)? onVideoShutdown;

  /// [start] finished — `true` if the engine runs. Lets the factory owner
  /// (`main.dart`, which wires the remote texture) react without starting
  /// the engine itself: the CALL SERVICE starts it, after hooking
  /// [onVideoShutdown] (S399, O-3).
  void Function(bool ok)? onStarted;

  /// Why the last [start] returned `false`, when the engine knows (S399,
  /// owner C8). Null after a successful start, and null when the open was
  /// refused for the rate — that reason already went out through
  /// [onVideoShutdown]. Read by the call service (via `dynamic`) to name the
  /// reason in `CALL_MEDIA_STATE` instead of "unspecified".
  VideoStartFailure? startFailure;

  // ── Getters ────────────────────────────────────────────────────────────

  bool get isRunning => _running;
  bool get isMuted => _muted;

  /// Texture ID for the remote peer's decoded video — an opaque int for a
  /// Flutter `Texture` widget. Null when the backend has no texture path or
  /// the session is not running.
  int? get textureId => _pipeline?.textureId;

  /// The verification report (I11). Null before [start].
  VideoReport? get report {
    try {
      return _pipeline?.report();
    } catch (_) {
      return null;
    }
  }

  /// The bandwidth estimator, exposed so the caller (V2.1) can feed it
  /// network stats (`recordSent`, `recordLost`, `updateRtt`).
  BandwidthEstimator? get estimator => _rateController?.estimator;

  // ── Lifecycle ──────────────────────────────────────────────────────────

  Future<bool> start() async {
    final ok = await _start();
    try {
      onStarted?.call(ok);
    } catch (e) {
      _log.warn('onStarted threw: $e');
    }
    return ok;
  }

  Future<bool> _start() async {
    if (_running) return true;
    startFailure = null;

    try {
      _sodium = SodiumFFI();
    } catch (e) {
      _log.warn('SodiumFFI unavailable — video disabled: $e');
      startFailure = VideoStartFailure.failed;
      return false;
    }

    const ceiling = kLiveMediaMaxFrameBytes;

    // Opened at medium. A camera whose smallest geometry lies above it answers
    // ERR_BELOW_DEVICE_MINIMUM (Erratum 8); then open one rung higher, up to
    // full, instead of going without own video (owner S431 E-15, answer 16 a).
    VideoQuality? openedQuality;
    for (final (quality, preset) in _kOpenRungs) {
      final config = VideoConfig(
        width: preset.width,
        height: preset.height,
        fps: preset.fps,
        targetBitrateKbps: preset.bitrateKbps,
        maxFrameBytes: ceiling,
      );

      final VideoOpenOutcome outcome;
      try {
        outcome = VideoPipeline.open(config);
      } on VideoLibraryNotAvailable catch (e) {
        _log.warn('No video backend: $e');
        startFailure = VideoStartFailure.of(e);
        return false;
      } on VideoPipelineException catch (e) {
        _log.warn('Video pipeline open failed: $e');
        startFailure = VideoStartFailure.of(e);
        return false;
      }

      switch (outcome) {
        case VideoOpenAccepted(:final pipeline):
          _pipeline = pipeline;
          openedQuality = quality;
        case VideoOpenBelowDeviceMinimum():
          _log.info('Video open: ${preset.width}x${preset.height} lies below the '
              'smallest geometry of this device (ERR_BELOW_DEVICE_MINIMUM), '
              'trying the next rung');
          continue;
        case VideoOpenRateUnachievable():
          final shutdown = videoOpenShutdownFor(outcome);
          if (shutdown != null) {
            onVideoShutdown?.call(shutdown.reason, shutdown.detail);
          }
          _log.info('Video open: rate unachievable at ceiling=$ceiling');
          return false;
      }
      break;
    }

    if (openedQuality == null) {
      // Even the largest rung lies below what this device can produce: no
      // own video on this device (reason NOT_SUPPORTED at the peer).
      _log.warn('Video open: every rung up to full lies below the smallest '
          'geometry of this device — no own video');
      startFailure = VideoStartFailure.unsupported;
      return false;
    }

    _rateController = VideoRateController(
      pipeline: _pipeline!,
      onWarning: _log.warn,
      initialQuality: openedQuality,
      deviceFloorQuality:
          openedQuality == VideoQuality.medium ? null : openedQuality,
    );

    try {
      _pipeline!.start();
    } catch (e) {
      _log.warn('Video pipeline start failed: $e');
      startFailure = VideoStartFailure.of(e);
      _pipeline!.close();
      _pipeline = null;
      _rateController = null;
      return false;
    }

    _running = true;
    _startReadLoop();
    _startRateControlLoop();

    final pipeline = _pipeline!;
    _log.info('Video engine started (H.264, ceiling=$ceiling, '
        'negotiated=${pipeline.negotiated})');

    // The remote picture (S442 V-3): on Apple the app registers the Flutter
    // texture now; [onStarted] then reports its id. A session without a
    // texture shows no remote picture — said once per session, on every
    // platform, instead of silently (owner S442 E-13, V-3 a).
    var textureNote = await pipeline.attachPlatformTexture();
    if (!_running || !identical(_pipeline, pipeline)) return true;
    int? textureId;
    try {
      textureId = pipeline.textureId;
    } on VideoPipelineException catch (e) {
      textureNote = '$e';
    }
    if (textureId == null) {
      _log.warn('video_texture none after start — the remote picture cannot '
          'be shown (${Platform.operatingSystem}, '
          'library=${pipeline.libraryPath}, '
          'registrar=${VideoPipeline.textureRegistrar != null}'
          '${textureNote == null ? '' : ', $textureNote'})');
    }
    return true;
  }

  void stop() {
    if (!_running && _pipeline == null) return;
    _running = false;

    _readTimer?.cancel();
    _readTimer = null;
    _rateControlTimer?.cancel();
    _rateControlTimer = null;

    try {
      onCaptureStop?.call();
    } catch (e) {
      _log.warn('onCaptureStop threw: $e');
    }

    // The verification report of this session (§17.5, ABI I11: "logged once
    // per call by the Dart layer"): one line, read at the end — its counters
    // describe the whole session — and before the pipeline closes. Codec,
    // size, backends and counters; no peer, no content.
    final sessionReport = report;
    if (sessionReport != null) _log.event(sessionReport.toLogLine());
    // S423 U-1: the refused frames of this session by check. Their sum is
    // what came back synchronously as ERR_DECODE; `decode_failures` above
    // minus this sum is what the backend's decode thread counted.
    if (_rejectsByClass.isNotEmpty) {
      final sum = _rejectsByClass.values.fold<int>(0, (a, b) => a + b);
      _log.info('video_rejects sync=$sum no_start_code=${_rejectsByClass['no_start_code'] ?? 0} '
          'flag_mismatch=${_rejectsByClass['flag_mismatch'] ?? 0} other=${_rejectsByClass['other'] ?? 0}');
    }
    _rejectsByClass.clear();
    _rejectsLogged = 0;
    _acceptsLogged = 0;

    try {
      _pipeline?.stop();
      _pipeline?.close();
    } catch (e) {
      _log.warn('Video pipeline close threw: $e');
    }
    _pipeline = null;
    _rateController = null;
    _hasSeenKeyframe = false;
    _consecutiveDecodeFailures = 0;

    _log.info('Video engine stopped');
  }

  // ── Outbound: capture → readEncoded → encrypt → onVideoFrame ──────────

  void _startReadLoop() {
    _readTimer = Timer.periodic(const Duration(milliseconds: 5), (_) {
      if (!_running || _muted) return;
      _readAndSend();
    });
  }

  void _readAndSend() {
    final pipeline = _pipeline;
    if (pipeline == null) return;

    try {
      final frame = pipeline.readEncoded(timeoutMs: 0);
      if (frame == null) return;

      final nonce = _sodium!.generateNonce();
      final encrypted =
          _sodium!.aesGcmEncrypt(frame.data, _sharedSecret, nonce);

      final videoFrame = proto.VideoFrame()
        ..sequenceNumber = _seqNum++
        ..flags = frame.flags
        ..width = pipeline.negotiated.width
        ..height = pipeline.negotiated.height
        ..nonce = nonce
        ..encryptedData = encrypted
        ..timestampMs = DateTime.now().millisecondsSinceEpoch & 0xFFFFFFFF;

      onVideoFrame?.call(videoFrame.writeToBuffer());
      _rateController?.estimator.recordSent();
    } catch (e) {
      _log.debug('readAndSend error: $e');
    }
  }

  // ── Inbound: decrypt → submitEncoded → native decoder → texture ───────

  void processReceivedFrame(Uint8List serializedFrame) {
    if (!_running || _pipeline == null) return;

    try {
      final videoFrame = proto.VideoFrame.fromBuffer(serializedFrame);
      final isKeyframe = (videoFrame.flags & kVideoFlagKeyframe) != 0;

      if (!_hasSeenKeyframe && !isKeyframe) {
        onKeyframeNeeded?.call();
        return;
      }

      final Uint8List decrypted;
      try {
        decrypted = _sodium!.aesGcmDecrypt(
          Uint8List.fromList(videoFrame.encryptedData),
          _sharedSecret,
          Uint8List.fromList(videoFrame.nonce),
        );
      } catch (_) {
        _log.debug(
            'Video frame decrypt failed (seq=${videoFrame.sequenceNumber})');
        return;
      }

      final result =
          _pipeline!.submitEncoded(decrypted, isKeyframe: isKeyframe);
      switch (result) {
        case VideoSubmitResult.accepted:
          if (_acceptsLogged < _kAcceptsLogged) {
            _acceptsLogged++;
            _log.info('video_accept #$_acceptsLogged key=$isKeyframe size=${decrypted.length} '
                'sender=${videoFrame.width}x${videoFrame.height} '
                'nal_types=${_annexBNalTypes(decrypted, max: 8).join(',')} '
                'own=${_pipeline!.negotiated.width}x${_pipeline!.negotiated.height}');
          }
          _hasSeenKeyframe = true;
          _consecutiveDecodeFailures = 0;
          _rateController?.estimator.recordReceived();
        case VideoSubmitResult.awaitingKeyframe:
          onKeyframeNeeded?.call();
        case VideoSubmitResult.decodeError:
          _noteRejectedFrame(decrypted, isKeyframe);
          _registerDecodeFailure();
      }
    } catch (e) {
      _registerDecodeFailure();
      _log.debug('Video frame processing error: $e');
    }
  }

  /// NAL unit types after each 4-byte Annex-B start code of [data], in order
  /// (at most [max]); a start code at the very end yields none.
  static List<int> _annexBNalTypes(Uint8List data, {int max = 16}) {
    final types = <int>[];
    for (var i = 0; i + 4 < data.length && types.length < max; i++) {
      if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1) {
        types.add(data[i + 4] & 0x1F);
      }
    }
    return types;
  }

  /// Class of a frame the decoder refused, by the Android backend's rule:
  /// `no_start_code`, `flag_mismatch` or `other`.
  static String _rejectClass(Uint8List data, {required bool isKeyframe}) {
    // NAL type after the LAST 4-byte start code (VideoSession.kt
    // `annexBFirstNalType`), -1 without one.
    var last = -1;
    for (var i = 0; i + 4 <= data.length; i++) {
      if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 0 && data[i + 3] == 1) {
        last = i + 4 < data.length ? data[i + 4] & 0x1F : -1;
      }
    }
    if (last < 0) return 'no_start_code';
    final bitstreamIsIdr = last == 5 || last == 7;
    if (isKeyframe != bitstreamIsIdr) return 'flag_mismatch';
    return 'other';
  }

  void _noteRejectedFrame(Uint8List data, bool isKeyframe) {
    final cls = _rejectClass(data, isKeyframe: isKeyframe);
    _rejectsByClass[cls] = (_rejectsByClass[cls] ?? 0) + 1;
    if (_rejectsLogged < _kRejectsLogged) {
      _rejectsLogged++;
      _log.info('video_reject #$_rejectsLogged class=$cls key=$isKeyframe '
          'size=${data.length} nal_types=${_annexBNalTypes(data, max: 8).join(',')} '
          'seen_keyframe=$_hasSeenKeyframe');
    }
  }

  void _registerDecodeFailure() {
    _consecutiveDecodeFailures++;
    if (_consecutiveDecodeFailures >= 3) {
      _consecutiveDecodeFailures = 0;
      _hasSeenKeyframe = false;
      onKeyframeNeeded?.call();
    }
  }

  // ── Rate control ──────────────────────────────────────────────────────

  void _startRateControlLoop() {
    _rateControlTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_running) return;
      // Nothing from rate control may leave this timer: an uncaught error
      // reaches PlatformDispatcher.onError and the crash dialog covers the
      // running call (S431 33.G14). Log it and keep ticking.
      try {
        _tickRateControl();
      } catch (e, st) {
        _log.warn('Video rate control tick failed, call continues: $e\n$st');
      }
    });
  }

  void _tickRateControl() {
    final controller = _rateController;
    if (controller == null) return;

    final outcome = controller.evaluateAndApply();
    switch (outcome) {
      case VideoRateControlUnchanged(:final estimate):
        if (estimate.needsKeyframe) _pipeline?.requestKeyframe();
      case VideoRateControlStepped(:final quality, :final estimate):
        _log.debug('Video rate stepped to $quality');
        if (estimate.needsKeyframe) _pipeline?.requestKeyframe();
      case VideoRateControlShutdown(:final reason, :final detail):
        _log.info('Video rate shutdown: $detail');
        _muted = true;
        _pipeline?.captureEnabled = false;
        onVideoShutdown?.call(reason, detail);
    }
  }

  // ── Control surface (call_service.dart dynamic dispatch) ──────────────

  void forceKeyframe() {
    _pipeline?.requestKeyframe();
  }

  set muted(bool value) {
    _muted = value;
    _pipeline?.captureEnabled = !value;
  }

  Future<bool> switchCamera() async {
    try {
      final switched = _pipeline?.switchCamera() ?? false;
      // The other camera may reach rungs this one could not (S431 E-14).
      if (switched) _rateController?.forgetUnreachableRungs();
      return switched;
    } catch (e) {
      _log.warn('switchCamera failed: $e');
      return false;
    }
  }

  void updateKey(Uint8List newKey) {
    _sharedSecret = Uint8List.fromList(newKey);
  }

  void reconfigureForScreenShare(
      int width, int height, int fps, int bitrateKbps) {
    final pipeline = _pipeline;
    if (pipeline == null) return;

    final config = VideoConfig(
      width: width,
      height: height,
      fps: fps,
      targetBitrateKbps: bitrateKbps,
      maxFrameBytes: pipeline.negotiated.maxFrameBytes,
    );

    try {
      pipeline.reconfigure(config);
      _log.info('Reconfigured for screen share: '
          '${width}x$height@${fps}fps ${bitrateKbps}kbps');
    } on VideoPipelineException catch (e) {
      _log.warn('Screen share reconfigure failed: $e');
    }
  }

  void restoreCameraDefaults() {
    final pipeline = _pipeline;
    if (pipeline == null) return;

    final config = VideoConfig(
      width: VideoPreset.medium.width,
      height: VideoPreset.medium.height,
      fps: VideoPreset.medium.fps,
      targetBitrateKbps: VideoPreset.medium.bitrateKbps,
      maxFrameBytes: pipeline.negotiated.maxFrameBytes,
    );

    try {
      pipeline.reconfigure(config);
      _rateController = VideoRateController(pipeline: pipeline);
      _log.info('Restored camera defaults');
    } on VideoPipelineException catch (e) {
      _log.warn('Camera restore reconfigure failed: $e');
    }
  }
}
