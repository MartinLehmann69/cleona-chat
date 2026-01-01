/// What one WebRTC door tunnel puts on the wire — a measurement, nothing
/// else (S462 E-2: "Was bei den neuen features … an messungen fehlt,
/// natürlich diese zu erst").
///
/// ── WHAT IT ANSWERS ───────────────────────────────────────────────────────
///
/// 1. G-13 a (S461 E-24): the consent checks of an open tunnel were approved
///    as standing traffic of about 11.2 MB per tunnel and day (both sides,
///    template `S461-VORLAGE-G7C-ZUSTIMMUNG.md` section 4, computed, not
///    measured). The meter counts every datagram the tunnel's own socket
///    sends and receives, split by the first byte as RFC 7983 §7 does it
///    (0–3 STUN, 20–63 DTLS, anything else "other"), and projects the STUN
///    bytes onto a day.
/// 2. G-7 c (S461 E-22, "Unterscheidbarkeit vom Browser"): the template
///    names the interval of the checks (Chrome about 2.5 s, fixed; Firefox
///    4–6 s, coefficient of variation about 0.06) and the fixed record pairs
///    of a 1,200-B cell (about 1,228 B and 105 B) as what an observer sees.
///    The meter keeps the mean and the coefficient of variation of the gaps
///    between outgoing STUN datagrams, and the most frequent DTLS datagram
///    sizes in each direction.
///
/// It sends nothing and runs on no clock: every value is taken when a
/// datagram passes, and the line is written once, when the tunnel ends
/// (working rule 5). Without the native stack no tunnel stands, so the
/// meter writes nothing either.
library;

import 'dart:math';
import 'dart:typed_data';

/// The classes of a datagram on a WebRTC 5-tuple (RFC 7983 §7).
const int kMeterStun = 0, kMeterDtls = 1, kMeterOther = 2;

/// Distinct DTLS datagram sizes kept per direction; a further size counts
/// only in the totals.
const int kMeterSizesAtMost = 16;

/// The class of [d] by its first byte (RFC 7983 §7).
int webrtcMeterClass(Uint8List d) {
  if (d.isEmpty) return kMeterOther;
  final b = d[0];
  if (b <= 3) return kMeterStun;
  if (b >= 20 && b <= 63) return kMeterDtls;
  return kMeterOther;
}

class WebrtcDoorMeter {
  /// `door` or `caller`.
  final String role;

  /// The counterpart, `ip:port`.
  final String peer;

  final DateTime Function() _now;
  final DateTime started;

  /// Datagrams and bytes per class, sent and received.
  final List<int> outCount = [0, 0, 0], outBytes = [0, 0, 0];
  final List<int> inCount = [0, 0, 0], inBytes = [0, 0, 0];

  /// DTLS datagram size → count, per direction (at most [kMeterSizesAtMost]).
  final Map<int, int> dtlsOutSizes = {}, dtlsInSizes = {};

  DateTime? _lastStunOut;
  int _gaps = 0;
  double _mean = 0, _m2 = 0;
  bool _written = false;

  WebrtcDoorMeter(this.role, this.peer, {DateTime Function()? now})
      : _now = now ?? DateTime.now,
        started = (now ?? DateTime.now)();

  /// A datagram the tunnel's socket sent.
  void out(Uint8List d) {
    final c = webrtcMeterClass(d);
    outCount[c]++;
    outBytes[c] += d.length;
    if (c == kMeterDtls) _size(dtlsOutSizes, d.length);
    if (c != kMeterStun) return;
    final t = _now(), last = _lastStunOut;
    _lastStunOut = t;
    if (last == null) return;
    // Welford: mean and variance of the gaps without keeping them.
    final x = t.difference(last).inMicroseconds / 1e6;
    _gaps++;
    final delta = x - _mean;
    _mean += delta / _gaps;
    _m2 += delta * (x - _mean);
  }

  /// A datagram the tunnel's socket received from the counterpart.
  void inbound(Uint8List d) {
    final c = webrtcMeterClass(d);
    inCount[c]++;
    inBytes[c] += d.length;
    if (c == kMeterDtls) _size(dtlsInSizes, d.length);
  }

  void _size(Map<int, int> m, int n) {
    if (m.containsKey(n) || m.length < kMeterSizesAtMost) {
      m[n] = (m[n] ?? 0) + 1;
    }
  }

  /// Seconds the tunnel stood so far.
  double get seconds => _now().difference(started).inMicroseconds / 1e6;

  /// Gaps between outgoing STUN datagrams measured.
  int get stunGaps => _gaps;

  /// Mean gap between outgoing STUN datagrams in seconds (0 without a gap).
  double get stunGapMean => _gaps == 0 ? 0 : _mean;

  /// Coefficient of variation of those gaps (0 with fewer than two).
  double get stunGapCv {
    if (_gaps < 2 || _mean == 0) return 0;
    return sqrt(_m2 / (_gaps - 1)) / _mean;
  }

  /// STUN bytes both ways, projected onto a day (0 before a second passed).
  double get stunBytesPerDay {
    final s = seconds;
    if (s < 1) return 0;
    return (outBytes[kMeterStun] + inBytes[kMeterStun]) * 86400 / s;
  }

  static String _top(Map<int, int> m) {
    final l = m.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return l.take(4).map((e) => '${e.key}×${e.value}').join(',');
  }

  /// The measurement line.
  String line() {
    String dir(List<int> n, List<int> b) =>
        'STUN ${n[kMeterStun]}/${b[kMeterStun]} B, '
        'DTLS ${n[kMeterDtls]}/${b[kMeterDtls]} B, '
        'other ${n[kMeterOther]}/${b[kMeterOther]} B';
    return 'WebRTC door meter ($role, $peer): '
        '${seconds.toStringAsFixed(1)} s; '
        'out ${dir(outCount, outBytes)}; in ${dir(inCount, inBytes)}; '
        'STUN out gap mean ${stunGapMean.toStringAsFixed(3)} s '
        'cv ${stunGapCv.toStringAsFixed(3)} over $_gaps; '
        'STUN both ways ${(stunBytesPerDay / 1e6).toStringAsFixed(2)} MB/day; '
        'DTLS sizes out [${_top(dtlsOutSizes)}] in [${_top(dtlsInSizes)}]';
  }

  /// Writes [line] to [report] once — at the end of the tunnel.
  void end(void Function(String)? report) {
    if (_written) return;
    _written = true;
    report?.call(line());
  }
}
