import 'dart:math';

import 'package:flutter/material.dart';

import 'package:cleona/core/stats/network_stats.dart';

/// v4_2 §25.4 "History": the readiness state and the answering neighbours
/// drawn over each other on one time axis, so that a drop of readiness can
/// be read against the loss of neighbours at the same moment.
///
/// The upper band is the state as a step line (`searching` low, `ready`
/// high), coloured like the health badge; the lower band is the number of
/// answering neighbours as a step line against the optimum of 32 (or the
/// highest number seen, if higher). Each point holds until the next one;
/// the last one holds until [now].
class ReadinessHistoryChart extends StatelessWidget {
  final List<HistoryPoint> points;
  final DateTime now;
  final Color readyColor;
  final Color connectingColor;
  final Color searchingColor;
  final Color neighbourColor;
  final Color gridColor;

  const ReadinessHistoryChart({
    super.key,
    required this.points,
    required this.now,
    required this.readyColor,
    required this.connectingColor,
    required this.searchingColor,
    required this.neighbourColor,
    required this.gridColor,
  });

  @override
  Widget build(BuildContext context) => SizedBox(
        height: 120,
        width: double.infinity,
        child: CustomPaint(
          painter: _HistoryPainter(this),
        ),
      );
}

/// The level of a readiness state in the upper band: 0 searching,
/// 1 connecting, 2 ready.
int readinessLevel(String state) => switch (state) {
      kStatsReady => 2,
      'connecting' => 1,
      _ => 0,
    };

class _HistoryPainter extends CustomPainter {
  final ReadinessHistoryChart c;
  _HistoryPainter(this.c);

  @override
  void paint(Canvas canvas, Size size) {
    final points = c.points;
    if (points.isEmpty) return;
    final start = points.first.at;
    final span = max(1, c.now.difference(start).inMilliseconds);
    double x(DateTime t) =>
        size.width * (t.difference(start).inMilliseconds / span).clamp(0.0, 1.0);

    const gap = 8.0;
    final bandH = (size.height - gap) / 2;
    final grid = Paint()
      ..color = c.gridColor
      ..strokeWidth = 1;
    canvas.drawLine(Offset(0, bandH), Offset(size.width, bandH), grid);
    canvas.drawLine(
        Offset(0, size.height), Offset(size.width, size.height), grid);

    // Upper band: the state, a coloured step per stretch.
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      final x0 = x(p.at);
      final x1 = i + 1 < points.length ? x(points[i + 1].at) : size.width;
      final level = readinessLevel(p.state);
      final top = bandH - (level + 1) / 3 * bandH;
      final color = switch (level) {
        2 => c.readyColor,
        1 => c.connectingColor,
        _ => c.searchingColor,
      };
      canvas.drawRect(Rect.fromLTRB(x0, top, max(x0 + 1, x1), bandH),
          Paint()..color = color.withValues(alpha: 0.6));
    }

    // Lower band: the answering neighbours, a step line.
    final top = bandH + gap;
    final scale = max(kNeighbourOptimum, points.map((p) => p.answering).reduce(max));
    double y(int n) => size.height - (n / scale) * (size.height - top);
    final line = Paint()
      ..color = c.neighbourColor
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    final path = Path()..moveTo(x(points.first.at), y(points.first.answering));
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      final x1 = i + 1 < points.length ? x(points[i + 1].at) : size.width;
      path
        ..lineTo(x(p.at), y(p.answering))
        ..lineTo(x1, y(p.answering));
    }
    canvas.drawPath(path, line);
    // The threshold of `ready` (two answering neighbours, §22.7.1).
    canvas.drawLine(Offset(0, y(2)), Offset(size.width, y(2)),
        grid..color = c.gridColor.withValues(alpha: 0.5));
  }

  @override
  bool shouldRepaint(_HistoryPainter old) =>
      old.c.points != c.points || old.c.now != c.now;
}
