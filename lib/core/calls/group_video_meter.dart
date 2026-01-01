// lib/core/calls/group_video_meter.dart
//
// The measuring tool of M-G (S461-MESSPLAN-GRUPPE3.md: "video ceiling in a
// group call", v4_2 §17.7 — "video is offered up to a participant count set
// by measurement, until then up to the mesh ceiling of 6"). It counts, per
// group call, what this device does with video:
//
//   * own video: frames handed to the network and their bytes (the encoder's
//     output, i.e. the own bitrate);
//   * per sender: fragments and whole frames that arrived over an admitted
//     edge, and their bytes (the bitrate this device receives from it);
//   * forwarding: video fragments and bytes this device passed on as a tree
//     node or broker (the load a ceiling of 6 puts on a forwarder).
//
// Where it is read (S462):
//   1. `GroupCallInfo` over IPC (`get_group_call_state`): `videoBytesSent`,
//      `videoFragmentsForwarded`, `videoBytesForwarded`, and per participant
//      `videoFramesFrom` / `videoFragmentsFrom` / `videoBytesFrom`. A reader
//      takes two readings and divides the byte difference by the time
//      between them (bitrate), as the frame windows of gui-33b do.
//   2. One log line per call when it ends, `M-G group video:` in the
//      identity's log (`GroupCallManager._endCall`), with the averages over
//      the call.
//
// No clock, no traffic: every count is a side effect of a frame that is sent,
// received or forwarded anyway (rule 5). Nothing here decides anything — the
// ceiling stays `GroupCallManager.maxParticipantsVideo` until the measurement
// sets it.
import 'dart:typed_data';

import 'package:cleona/generated/proto/app_payloads.pb.dart' as proto;

/// The video of one sender as this device received it.
class GroupVideoFlow {
  /// Fragments (group media bodies) that arrived.
  int fragments = 0;

  /// Whole frames begun: a fragment with index 0, or an unfragmented frame.
  /// Counted at the first fragment — a frame whose later fragment is lost
  /// still counts here (the receiver drops it; this is the sender's rate).
  int frames = 0;

  /// Bytes of the bodies that arrived.
  int bytes = 0;

  Map<String, dynamic> toJson() =>
      {'frames': frames, 'fragments': fragments, 'bytes': bytes};
}

class GroupVideoMeter {
  GroupVideoMeter({DateTime? startedAt})
      : startedAt = startedAt ?? DateTime.now();

  final DateTime startedAt;

  int framesSent = 0;
  int bytesSent = 0;
  int fragmentsForwarded = 0;
  int bytesForwarded = 0;

  /// By sender (user id hex).
  final Map<String, GroupVideoFlow> received = {};

  /// One own frame went to the network ([frameBytes] = serialized frame).
  void recordSent(int frameBytes) {
    framesSent++;
    bytesSent += frameBytes;
  }

  /// One video body of [senderHex] arrived over an admitted edge.
  void recordReceived(String senderHex, Uint8List body) {
    final flow = received.putIfAbsent(senderHex, GroupVideoFlow.new);
    flow.fragments++;
    flow.bytes += body.length;
    if (_beginsFrame(body)) flow.frames++;
  }

  /// One video fragment was passed on to [links] tree links or pair members.
  void recordForwarded(int bodyBytes, int links) {
    if (links <= 0) return;
    fragmentsForwarded += links;
    bytesForwarded += bodyBytes * links;
  }

  /// The body begins a frame: an unfragmented `VideoFrame` or fragment 0.
  /// A body that is no `VideoFrame` counts as a fragment only.
  static bool _beginsFrame(Uint8List body) {
    try {
      final f = proto.VideoFrame.fromBuffer(body);
      return f.fragmentTotal <= 1 || f.fragmentIndex == 0;
    } catch (_) {
      return false;
    }
  }

  static int _kbps(int bytes, Duration d) =>
      d.inMilliseconds <= 0 ? 0 : (bytes * 8) ~/ d.inMilliseconds;

  /// The line logged when the call ends: averages over [length]; [roster] is
  /// the number of participants the call knew (invited or joined).
  String summary(Duration length, int roster) {
    final s = length.inMilliseconds / 1000.0;
    final b = StringBuffer('M-G group video: roster=$roster '
        'duration_s=${s.toStringAsFixed(1)} '
        'sent_frames=$framesSent sent_bytes=$bytesSent '
        'sent_kbps=${_kbps(bytesSent, length)} '
        'forwarded_fragments=$fragmentsForwarded '
        'forwarded_bytes=$bytesForwarded '
        'forwarded_kbps=${_kbps(bytesForwarded, length)}');
    final senders = received.keys.toList()..sort();
    for (final hex in senders) {
      final f = received[hex]!;
      final short = hex.length > 8 ? hex.substring(0, 8) : hex;
      b.write(' from_$short=frames:${f.frames},fragments:${f.fragments},'
          'bytes:${f.bytes},kbps:${_kbps(f.bytes, length)}');
    }
    return b.toString();
  }
}
