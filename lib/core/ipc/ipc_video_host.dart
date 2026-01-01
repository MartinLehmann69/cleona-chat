/// Video in a desktop call — the window's half of the frame way (S461 V-2;
/// the daemon's half and the reasons are in `ipc_video_relay.dart`).
///
/// The window builds the real engines here, with the factories the app
/// hands in (`main.dart`: `_createVideoEngine`, which also wires the remote
/// texture, and the group receiver whose textures go to the group tiles).
/// Camera, hardware codec, decoder and texture run in this process; every
/// encrypted frame goes to the daemon and comes from it.
///
/// This file has no Flutter import: the factories bring what needs one.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cleona/core/calls/group_video_receiver.dart'
    show GroupVideoInput;
import 'package:cleona/core/ipc/ipc_video_relay.dart' show VideoRelayWire;
import 'package:cleona/core/log/clogger.dart';

/// The window's video host: one per IPC client.
class IpcVideoHost {
  IpcVideoHost({
    required this.createEngine,
    required this.createGroupReceiver,
    String? profileDir,
  }) : _log = CLogger.get('video-host', profileDir: profileDir);

  /// Builds the real engine (`VideoEngine`) — `dynamic` like everywhere an
  /// engine is held, so this file does not import the engine.
  final dynamic Function(Uint8List callKey, void Function(Uint8List) onFrame)
      createEngine;

  /// Builds the real group receiver (`GroupVideoReceiver`), its texture
  /// callback already wired to the tiles.
  final GroupVideoInput Function() createGroupReceiver;

  final CLogger _log;

  /// Sends one request to the daemon without waiting for an answer. Set by
  /// the IPC client while it is connected, `null` otherwise.
  void Function(String command, Map<String, dynamic> params)? _send;

  final Map<int, dynamic> _engines = {};
  final Map<int, GroupVideoInput> _receivers = {};

  /// The connection to the daemon stands; [send] carries the requests.
  void attach(void Function(String command, Map<String, dynamic> params) send) {
    _send = send;
  }

  /// The connection broke: the daemon has ended every session of this
  /// window (`IpcVideoRelay.hostLost`), so the camera and the decoders here
  /// close too — nothing runs on without a call behind it.
  void detach() {
    _send = null;
    for (final sid in List.of(_engines.keys)) {
      _closeEngine(sid);
    }
    for (final sid in List.of(_receivers.keys)) {
      _closeReceiver(sid);
    }
  }

  /// The camera switch of the running 1:1 or own group video (a tap in this
  /// window). `false` when no engine runs or the device has one camera.
  Future<bool> switchCamera() async {
    for (final engine in _engines.values) {
      try {
        if (engine.isRunning == true) {
          return await engine.switchCamera() as bool? ?? false;
        }
      } catch (e) {
        _log.debug('switchCamera failed: $e');
      }
    }
    return false;
  }

  void _out(String command, Map<String, dynamic> params) {
    final send = _send;
    if (send == null) return;
    try {
      send(command, params);
    } catch (e) {
      _log.debug('video host: send $command failed: $e');
    }
  }

  /// One event of the frame way ([VideoRelayWire.toHost]).
  void handleEvent(String event, Map<String, dynamic> d) {
    final sid = d['sid'];
    if (sid is! int) return;
    switch (event) {
      case VideoRelayWire.open:
        final key = _key(d['key']);
        if (key == null) {
          // No usable call key: no engine, and the daemon hears it at once
          // instead of waiting for its start timeout (S462).
          _log.warn('video session $sid: open without a 32-byte key — refused');
          _out(VideoRelayWire.started,
              {'sid': sid, 'ok': false, 'failure': 'failed'});
          return;
        }
        unawaited(_openEngine(sid, key, d['muted'] == true));
      case VideoRelayWire.frameIn:
        final frame =
            VideoRelayWire.bytes(d['frame'], VideoRelayWire.maxFrameBytes);
        if (frame == null) {
          _refused(sid, 'frame');
          return;
        }
        _call(sid, (e) => e.processReceivedFrame(frame));
      case VideoRelayWire.keyframe:
        _call(sid, (e) => e.forceKeyframe());
      case VideoRelayWire.mute:
        final muted = d['muted'] == true;
        _call(sid, (e) => e.muted = muted);
      case VideoRelayWire.key:
        final key = _key(d['key']);
        if (key != null) _call(sid, (e) => e.updateKey(key));
      case VideoRelayWire.loss:
        final expected = d['expected'], lost = d['lost'], rtt = d['rtt'];
        if (expected is int && lost is int) {
          _call(sid, (e) {
            final estimator = e.estimator;
            if (estimator == null) return;
            estimator.recordLossReport(expected: expected, lost: lost);
            if (rtt is int) estimator.updateRtt(rtt);
          });
        }
      case VideoRelayWire.screenShare:
        final w = d['width'], h = d['height'], fps = d['fps'], kbps = d['kbps'];
        if (w is int && h is int && fps is int && kbps is int) {
          _call(sid, (e) => e.reconfigureForScreenShare(w, h, fps, kbps));
        }
      case VideoRelayWire.cameraDefaults:
        _call(sid, (e) => e.restoreCameraDefaults());
      case VideoRelayWire.close:
        _closeEngine(sid);
      case VideoRelayWire.rxOpen:
        _openReceiver(sid);
      case VideoRelayWire.rxKey:
        final sender = d['sender'];
        final key = _key(d['key']);
        if (sender is String && key != null) {
          _receivers[sid]?.setPeerSendKey(sender, key);
        }
      case VideoRelayWire.rxFragment:
        final sender = d['sender'];
        final body =
            VideoRelayWire.bytes(d['body'], VideoRelayWire.maxFragmentBytes);
        if (body == null) {
          _refused(sid, 'group fragment');
          return;
        }
        if (sender is String) _receivers[sid]?.addFragment(sender, body);
      case VideoRelayWire.rxRemove:
        final sender = d['sender'];
        if (sender is String) _receivers[sid]?.removePeer(sender);
      case VideoRelayWire.rxClose:
        _closeReceiver(sid);
    }
  }

  void _call(int sid, void Function(dynamic engine) f) {
    final engine = _engines[sid];
    if (engine == null) return;
    try {
      f(engine);
    } catch (e) {
      _log.debug('video session $sid: $e');
    }
  }

  Future<void> _openEngine(int sid, Uint8List key, bool muted) async {
    _closeEngine(sid);
    final dynamic engine;
    try {
      engine = createEngine(key, (frame) => _out(VideoRelayWire.frameOut,
          {'sid': sid, 'frame': base64Encode(frame)}));
    } catch (e) {
      _log.warn('video session $sid: engine could not be built: $e');
      _out(VideoRelayWire.started,
          {'sid': sid, 'ok': false, 'failure': 'failed'});
      return;
    }
    _engines[sid] = engine;
    try {
      engine.onKeyframeNeeded =
          () => _out(VideoRelayWire.keyframeNeeded, {'sid': sid});
      // CHAINED: the factory's own hook clears the remote texture.
      final dynamic previous = engine.onVideoShutdown;
      engine.onVideoShutdown = (dynamic reason, dynamic detail) {
        if (previous != null) {
          try {
            previous(reason, detail);
          } catch (_) {}
        }
        // `Enum.name` is an extension member: through `dynamic` it throws
        // (S462-RCA-E2E-64G03.md) — test the type instead.
        final String name =
            reason is Enum ? reason.name : 'bandwidthInsufficient';
        _out(VideoRelayWire.shutdown,
            {'sid': sid, 'reason': name, 'detail': '$detail'});
      };
    } catch (e) {
      _log.debug('video session $sid: hooks not available: $e');
    }
    bool ok;
    try {
      ok = (await engine.start()) == true;
    } catch (e) {
      _log.warn('video session $sid: start threw: $e');
      ok = false;
    }
    if (!identical(_engines[sid], engine)) {
      // Closed while it started.
      try {
        engine.stop();
      } catch (_) {}
      return;
    }
    String? failure;
    if (!ok) {
      // S462 (S462-RCA-E2E-64G03.md): `(x as dynamic)?.name` threw for the
      // enum (an extension member), the empty catch hid it, and every start
      // failure reached the daemon as "failed" — a desktop without a camera
      // showed `startFailed` instead of `notSupported` (§17.5).
      try {
        final Object? f = engine.startFailure;
        if (f is Enum) failure = f.name;
      } catch (_) {}
      _engines.remove(sid);
      try {
        engine.stop();
      } catch (_) {}
    } else if (muted) {
      try {
        engine.muted = true;
      } catch (_) {}
    }
    _log.info('video session $sid: ${ok ? 'running' : 'did not start ($failure)'}');
    _out(VideoRelayWire.started, {
      'sid': sid,
      'ok': ok,
      'failure': ?failure,
    });
  }

  void _closeEngine(int sid) {
    final engine = _engines.remove(sid);
    if (engine == null) return;
    try {
      engine.stop();
    } catch (e) {
      _log.debug('video session $sid: stop threw: $e');
    }
  }

  void _openReceiver(int sid) {
    _closeReceiver(sid);
    final GroupVideoInput receiver;
    try {
      receiver = createGroupReceiver();
    } catch (e) {
      _log.warn('group video $sid: receiver could not be built: $e');
      return;
    }
    receiver.onKeyframeNeeded = (sender) => _out(
        VideoRelayWire.rxKeyframeNeeded, {'sid': sid, 'sender': sender});
    _receivers[sid] = receiver;
  }

  void _closeReceiver(int sid) {
    final receiver = _receivers.remove(sid);
    if (receiver == null) return;
    try {
      receiver.dispose();
    } catch (_) {}
  }

  /// A call key or send key: exactly [VideoRelayWire.keyBytes], else `null`.
  static Uint8List? _key(Object? v) {
    final k = VideoRelayWire.bytes(v, VideoRelayWire.keyBytes);
    return k != null && k.length == VideoRelayWire.keyBytes ? k : null;
  }

  /// Bodies from the daemon refused by [VideoRelayWire.bytes] (S462):
  /// missing, no base64, or larger than the call path can carry.
  int refusedBodies = 0;

  void _refused(int sid, String what) {
    if (refusedBodies++ % 100 == 0) {
      _log.warn('video session $sid: a $what from the daemon refused '
          '(missing or too large); $refusedBodies so far');
    }
  }
}
