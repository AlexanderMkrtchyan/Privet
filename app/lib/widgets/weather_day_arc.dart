import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:intl/intl.dart';

import '../theme.dart';
import '../util/low_resource.dart';
import '../util/weather.dart';
import 'weather_stick_figure.dart';

/// Day scene + boxing figure on the horizon.
/// Weather FX comes from the live forecast ([fxKind]), not a test picker.
class WeatherDayArcCard extends StatefulWidget {
  const WeatherDayArcCard({
    super.key,
    required this.day,
    required this.liveNow,
    required this.fxKind,
    required this.windSpeedKmh,
    required this.windDirectionDeg,
    required this.cloudCover,
    this.flush = false,
    this.sceneHeight,
  });

  final WeatherDayPoint? day;
  final bool liveNow;
  final WeatherFxKind fxKind;
  final double windSpeedKmh;
  final double windDirectionDeg;
  final int cloudCover;

  /// Edge-to-edge inside a sky hero — no card chrome.
  final bool flush;

  /// Override default scene height (desktop full-bleed hero).
  final double? sceneHeight;

  @override
  State<WeatherDayArcCard> createState() => _WeatherDayArcCardState();
}

class _WeatherDayArcCardState extends State<WeatherDayArcCard> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final day = widget.day;
    final rise = day?.sunrise;
    final set = day?.sunset;
    final timeFmt = DateFormat.Hm();

    final now = DateTime.now();
    // Figure path = full local day 00:00→24:00. Daylight is separate (sky/FX).
    var progress = 0.5;
    var daylight = true;
    if (widget.liveNow) {
      progress = _dayFraction(now);
      if (rise != null && set != null) {
        daylight = !now.isBefore(rise) && !now.isAfter(set);
      }
    } else if (day != null) {
      progress = 0.5;
      daylight = true;
    }

    final windSpeed = widget.windSpeedKmh;
    final windDir = widget.windDirectionDeg;
    final fx = widget.fxKind;

    const figureW = 42.0;
    const figureH = 68.0;
    final sceneH = widget.sceneHeight ?? 168.0;

    final flush = widget.flush;
    // Flush hero: FX starts at the top edge (under panel title).
    final stageH = flush ? sceneH + 28 : sceneH;
    return Container(
      padding: flush
          ? const EdgeInsets.fromLTRB(0, 0, 0, 2)
          : const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: flush
          ? null
          : BoxDecoration(
              color: PrivetTheme.panelElevated,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: PrivetTheme.line),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!flush) ...[
            Row(
              children: [
                Icon(
                  daylight ? Icons.wb_sunny_rounded : Icons.nights_stay_rounded,
                  size: 16,
                  color: PrivetTheme.signal,
                ),
                const SizedBox(width: 6),
                Text(
                  daylight ? 'Day' : 'Night',
                  style: TextStyle(
                    color: PrivetTheme.mist,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const Spacer(),
                Text(
                  fx.label,
                  style: TextStyle(
                    color: PrivetTheme.mist,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          LayoutBuilder(
            builder: (context, constraints) {
              final size = Size(constraints.maxWidth, stageH);
              final geo = _DaySkyGeo(size);
              // 24h path along the ground: 00:00 left → 24:00 right.
              final feet = geo.groundAt(progress);
              final riseFrac = rise == null ? null : _dayFraction(rise);
              final setFrac = set == null ? null : _dayFraction(set);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    height: stageH,
                    width: double.infinity,
                    child: Stack(
                      clipBehavior: Clip.hardEdge,
                      children: [
                        Positioned.fill(
                          child: CustomPaint(
                            painter: _SunArcPainter(
                              progress: progress,
                              daylight: daylight,
                              signal: PrivetTheme.signal,
                              mist: PrivetTheme.mist,
                              paper: PrivetTheme.paper,
                              ink: PrivetTheme.ink,
                              line: PrivetTheme.line,
                            ),
                          ),
                        ),
                        Positioned.fill(
                          child: _WeatherFxLayer(
                            kind: fx,
                            windSpeedKmh: windSpeed,
                            windDirectionDeg: windDir,
                            daylight: daylight,
                            signal: PrivetTheme.signal,
                            mist: PrivetTheme.mist,
                            paper: PrivetTheme.paper,
                            ink: PrivetTheme.ink,
                          ),
                        ),
                        if (flush)
                          Positioned(
                            left: 12,
                            right: 12,
                            top: 4,
                            child: Row(
                              children: [
                                Icon(
                                  daylight
                                      ? Icons.wb_sunny_rounded
                                      : Icons.nights_stay_rounded,
                                  size: 16,
                                  color: PrivetTheme.signal,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  daylight ? 'Day' : 'Night',
                                  style: TextStyle(
                                    color: PrivetTheme.mist,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const Spacer(),
                                Text(
                                  fx.label,
                                  style: TextStyle(
                                    color: PrivetTheme.mist,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        Positioned(
                          left: (feet.dx - figureW / 2)
                              .clamp(0.0, size.width - figureW),
                          top: feet.dy - figureH + 2,
                          width: figureW,
                          height: figureH,
                          child: WeatherStickFigure(
                            color: PrivetTheme.paper,
                            width: figureW,
                            height: figureH,
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Continuous 24h strip under the dirt: night / day / golden / now.
                  SizedBox(
                    height: 30,
                    width: double.infinity,
                    child: CustomPaint(
                      painter: _DayTimelinePainter(
                        progress: progress,
                        sunriseFrac: riseFrac,
                        sunsetFrac: setFrac,
                        sunriseLabel:
                            rise == null ? null : timeFmt.format(rise),
                        sunsetLabel: set == null ? null : timeFmt.format(set),
                        nowLabel: widget.liveNow ? timeFmt.format(now) : null,
                        showNow: widget.liveNow,
                        signal: PrivetTheme.signal,
                        mist: PrivetTheme.mist,
                        paper: PrivetTheme.paper,
                        ink: PrivetTheme.ink,
                        left: geo.center.dx - geo.radiusX,
                        right: geo.center.dx + geo.radiusX,
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

/// Local-day fraction: 00:00 → 0, 24:00 → 1.
double _dayFraction(DateTime t) {
  final start = DateTime(t.year, t.month, t.day);
  return (t.difference(start).inSeconds / 86400).clamp(0.0, 1.0);
}

/// ~1 hour as a fraction of the local day (golden-hour window).
const double _goldenHourFrac = 1.0 / 24.0;

/// Continuous day strip under the ground: night / day / golden hour + now dot.
class _DayTimelinePainter extends CustomPainter {
  _DayTimelinePainter({
    required this.progress,
    required this.sunriseFrac,
    required this.sunsetFrac,
    required this.sunriseLabel,
    required this.sunsetLabel,
    required this.nowLabel,
    required this.showNow,
    required this.signal,
    required this.mist,
    required this.paper,
    required this.ink,
    required this.left,
    required this.right,
  });

  final double progress;
  final double? sunriseFrac;
  final double? sunsetFrac;
  final String? sunriseLabel;
  final String? sunsetLabel;
  final String? nowLabel;
  final bool showNow;
  final Color signal;
  final Color mist;
  final Color paper;
  final Color ink;
  final double left;
  final double right;

  @override
  void paint(Canvas canvas, Size size) {
    final trackTop = 5.0;
    final trackH = 5.0;
    final y = trackTop + trackH / 2;
    final span = (right - left).clamp(1.0, size.width);
    double xAt(double t) => left + span * t.clamp(0.0, 1.0);

    final night = Color.lerp(ink, const Color(0xFF5B6F9A), 0.55)!;
    final day = Color.lerp(signal, paper, 0.55)!;
    final golden = const Color(0xFFE8A84A);

    final trackR = RRect.fromLTRBR(
      left,
      trackTop,
      right,
      trackTop + trackH,
      Radius.circular(trackH / 2),
    );

    // Base night track across the full day.
    canvas.drawRRect(
      trackR,
      Paint()..color = night.withValues(alpha: 0.55),
    );

    final rise = sunriseFrac;
    final set = sunsetFrac;
    if (rise != null && set != null && set > rise) {
      // Daylight band.
      final dayRect = RRect.fromLTRBR(
        xAt(rise),
        trackTop,
        xAt(set),
        trackTop + trackH,
        Radius.circular(trackH / 2),
      );
      canvas.drawRRect(
        dayRect,
        Paint()..color = day.withValues(alpha: 0.85),
      );

      // Morning + evening golden hour overlays.
      final morningEnd = math.min(rise + _goldenHourFrac, set);
      final eveningStart = math.max(set - _goldenHourFrac, rise);
      final goldPaint = Paint()..color = golden.withValues(alpha: 0.92);
      if (morningEnd > rise) {
        canvas.drawRRect(
          RRect.fromLTRBR(
            xAt(rise),
            trackTop,
            xAt(morningEnd),
            trackTop + trackH,
            Radius.circular(trackH / 2),
          ),
          goldPaint,
        );
      }
      if (set > eveningStart) {
        canvas.drawRRect(
          RRect.fromLTRBR(
            xAt(eveningStart),
            trackTop,
            xAt(set),
            trackTop + trackH,
            Radius.circular(trackH / 2),
          ),
          goldPaint,
        );
      }

      // Soft edge ticks at sunrise / sunset.
      final tickPaint = Paint()
        ..color = paper.withValues(alpha: 0.72)
        ..strokeWidth = 1.2
        ..strokeCap = StrokeCap.round;
      for (final t in [rise, set]) {
        final x = xAt(t);
        canvas.drawLine(
          Offset(x, trackTop - 2.5),
          Offset(x, trackTop + trackH + 2.5),
          tickPaint,
        );
      }

      _paintTimeLabel(
        canvas,
        text: sunriseLabel,
        x: xAt(rise),
        y: trackTop + trackH + 5,
        color: mist,
        maxWidth: size.width,
      );
      _paintTimeLabel(
        canvas,
        text: sunsetLabel,
        x: xAt(set),
        y: trackTop + trackH + 5,
        color: mist,
        maxWidth: size.width,
      );
    }

    // Hairline frame so the strip reads as one continuous object.
    canvas.drawRRect(
      trackR,
      Paint()
        ..color = paper.withValues(alpha: 0.14)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.8,
    );

    if (showNow) {
      final nx = xAt(progress);
      // Soft glow under the now-dot.
      canvas.drawCircle(
        Offset(nx, y),
        7.5,
        Paint()..color = signal.withValues(alpha: 0.22),
      );
      canvas.drawCircle(
        Offset(nx, y),
        4.2,
        Paint()..color = signal,
      );
      canvas.drawCircle(
        Offset(nx, y),
        2.0,
        Paint()..color = paper,
      );
      if (nowLabel != null) {
        _paintTimeLabel(
          canvas,
          text: nowLabel,
          x: nx,
          y: trackTop - 12,
          color: signal,
          maxWidth: size.width,
          bold: true,
        );
      }
    }
  }

  void _paintTimeLabel(
    Canvas canvas, {
    required String? text,
    required double x,
    required double y,
    required Color color,
    required double maxWidth,
    bool bold = false,
  }) {
    if (text == null || text.isEmpty) return;
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: bold ? 10 : 9.5,
          fontWeight: bold ? FontWeight.w800 : FontWeight.w600,
          height: 1,
          letterSpacing: 0.1,
        ),
      ),
      textDirection: ui.TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final dx = (x - tp.width / 2)
        .clamp(0.0, math.max(0.0, maxWidth - tp.width))
        .toDouble();
    tp.paint(canvas, Offset(dx, y));
  }

  @override
  bool shouldRepaint(covariant _DayTimelinePainter old) =>
      old.progress != progress ||
      old.sunriseFrac != sunriseFrac ||
      old.sunsetFrac != sunsetFrac ||
      old.sunriseLabel != sunriseLabel ||
      old.sunsetLabel != sunsetLabel ||
      old.nowLabel != nowLabel ||
      old.showNow != showNow ||
      old.signal != signal ||
      old.mist != mist ||
      old.paper != paper ||
      old.ink != ink ||
      old.left != left ||
      old.right != right;
}

class _DaySkyGeo {
  _DaySkyGeo(Size size)
      : rect = Rect.fromLTRB(18, 22, size.width - 18, size.height - 16),
        center = Offset(size.width / 2, size.height - 16),
        radiusX = (size.width - 36) / 2,
        radiusY = (size.height - 38) * 0.92;

  final Rect rect;
  final Offset center;
  final double radiusX;
  final double radiusY;

  double get horizonY => center.dy;

  /// Linear ground path for the 24h clock: left = 00:00, right = 24:00.
  Offset groundAt(double t) {
    final u = t.clamp(0.0, 1.0);
    return Offset(center.dx - radiusX + 2 * radiusX * u, horizonY);
  }

  Offset pointOnArc(double t) {
    final angle = math.pi * (1 - t.clamp(0.0, 1.0));
    return Offset(
      center.dx + radiusX * math.cos(angle),
      center.dy - radiusY * math.sin(angle),
    );
  }
}

class _SunArcPainter extends CustomPainter {
  _SunArcPainter({
    required this.progress,
    required this.daylight,
    required this.signal,
    required this.mist,
    required this.paper,
    required this.ink,
    required this.line,
  });

  final double progress;
  final bool daylight;
  final Color signal;
  final Color mist;
  final Color paper;
  final Color ink;
  final Color line;

  @override
  void paint(Canvas canvas, Size size) {
    final geo = _DaySkyGeo(size);
    final feetX = geo.groundAt(progress).dx;

    // Full-bleed wash from the top — no curved outline.
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(size.width / 2, 0),
          Offset(size.width / 2, geo.horizonY),
          [
            signal.withValues(alpha: daylight ? 0.07 : 0.03),
            ink.withValues(alpha: 0.18),
            ink.withValues(alpha: 0.0),
          ],
          const [0.0, 0.72, 1.0],
        ),
    );

    _paintGround(
      canvas,
      size: size,
      horizonY: geo.horizonY,
      feetX: feetX,
    );
  }

  void _paintGround(
    Canvas canvas, {
    required Size size,
    required double horizonY,
    required double feetX,
  }) {
    final left = 6.0;
    final right = size.width - 6.0;
    // Real dirt / foliage tones — not UI mist/ink.
    const dirt = Color(0xFF6B5344);
    const dirtDark = Color(0xFF4A3A30);
    const trunk = Color(0xFF5A4638);
    const canopyFar = Color(0xFF4A5A40);
    const canopyFarDark = Color(0xFF3A4634);
    const palm = Color(0xFF6A7F52);
    const palmDark = Color(0xFF4E5E3C);
    const stone = Color(0xFF8A8378);
    const stoneEdge = Color(0xFF5E574F);
    final dim = daylight ? 1.0 : 0.72;

    // Background trees first (sit on the horizon, muted).
    final treeL = feetX < size.width * 0.4 ? size.width * 0.22 : size.width * 0.16;
    final treeR = feetX > size.width * 0.6 ? size.width * 0.78 : size.width * 0.84;
    _drawBgTree(
      canvas,
      base: Offset(treeL, horizonY + 1),
      height: 34,
      dim: dim,
      trunkColor: trunk,
      canopy: canopyFar,
      canopyDark: canopyFarDark,
    );
    _drawBgTree(
      canvas,
      base: Offset(treeR, horizonY + 1),
      height: 28,
      dim: dim * 0.92,
      trunkColor: trunk,
      canopy: canopyFar,
      canopyDark: canopyFarDark,
    );

    // Thin soil ribbon (~8–10px), slight uneven top.
    final soil = Path()..moveTo(left, horizonY + 10);
    const steps = 20;
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      final x = left + (right - left) * t;
      final bump = math.sin(t * math.pi * 4.5 + 0.6) * 1.1;
      final nearFeet = (1.0 - ((x - feetX).abs() / 28.0).clamp(0.0, 1.0));
      soil.lineTo(x, horizonY + 0.5 + bump * (1.0 - nearFeet * 0.8));
    }
    soil
      ..lineTo(right, horizonY + 10)
      ..lineTo(left, horizonY + 10)
      ..close();
    canvas.drawPath(
      soil,
      Paint()
        ..shader = ui.Gradient.linear(
          Offset(size.width / 2, horizonY),
          Offset(size.width / 2, horizonY + 10),
          [
            dirt.withValues(alpha: 0.78 * dim),
            dirtDark.withValues(alpha: 0.9 * dim),
          ],
        ),
    );
    final edge = Path()..moveTo(left, horizonY + 0.5);
    for (var i = 0; i <= steps; i++) {
      final t = i / steps;
      final x = left + (right - left) * t;
      final bump = math.sin(t * math.pi * 4.5 + 0.6) * 1.1;
      final nearFeet = (1.0 - ((x - feetX).abs() / 28.0).clamp(0.0, 1.0));
      edge.lineTo(x, horizonY + 0.5 + bump * (1.0 - nearFeet * 0.8));
    }
    canvas.drawPath(
      edge,
      Paint()
        ..color = dirt.withValues(alpha: 0.95 * dim)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );

    // Foreground parlor-palm bushes (arching fronds).
    final palmA = feetX < size.width * 0.45 ? size.width * 0.80 : size.width * 0.14;
    final palmB = feetX < size.width * 0.55 ? size.width * 0.10 : size.width * 0.88;
    _drawPalmBush(
      canvas,
      base: Offset(palmA, horizonY + 3),
      scale: 1.0,
      dim: dim,
      leaf: palm,
      leafDark: palmDark,
    );
    _drawPalmBush(
      canvas,
      base: Offset(palmB, horizonY + 3),
      scale: 0.82,
      dim: dim,
      leaf: palm,
      leafDark: palmDark,
    );

    // A few stones in front.
    final rockPaint = Paint()..color = stone.withValues(alpha: 0.88 * dim);
    final rockStroke = Paint()
      ..color = stoneEdge.withValues(alpha: 0.75 * dim)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;
    final rocks = <(double, double, double)>[
      (size.width * 0.34, 4.0, 2.3),
      (size.width * 0.57, 3.2, 1.9),
      (size.width * 0.92, 3.6, 2.1),
    ];
    for (final (rx, rw, rh) in rocks) {
      if ((rx - feetX).abs() < 22) continue;
      final rect = RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(rx, horizonY + 3.2),
          width: rw,
          height: rh,
        ),
        Radius.circular(rh * 0.4),
      );
      canvas.drawRRect(rect, rockPaint);
      canvas.drawRRect(rect, rockStroke);
    }
  }

  void _drawBgTree(
    Canvas canvas, {
    required Offset base,
    required double height,
    required double dim,
    required Color trunkColor,
    required Color canopy,
    required Color canopyDark,
  }) {
    final trunkH = height * 0.42;
    final trunkW = math.max(1.6, height * 0.05);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(base.dx, base.dy - trunkH * 0.5),
          width: trunkW,
          height: trunkH,
        ),
        const Radius.circular(1),
      ),
      Paint()..color = trunkColor.withValues(alpha: 0.55 * dim),
    );
    final crownY = base.dy - trunkH - height * 0.12;
    final rw = height * 0.42;
    final rh = height * 0.36;
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(base.dx, crownY),
        width: rw * 2,
        height: rh * 2,
      ),
      Paint()..color = canopy.withValues(alpha: 0.42 * dim),
    );
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(base.dx - rw * 0.25, crownY + rh * 0.1),
        width: rw * 1.35,
        height: rh * 1.25,
      ),
      Paint()..color = canopyDark.withValues(alpha: 0.38 * dim),
    );
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(base.dx + rw * 0.3, crownY - rh * 0.05),
        width: rw * 1.1,
        height: rh,
      ),
      Paint()..color = canopy.withValues(alpha: 0.35 * dim),
    );
  }

  /// Indoor parlor-palm style: arching lance leaves from a low crown.
  void _drawPalmBush(
    Canvas canvas, {
    required Offset base,
    required double scale,
    required double dim,
    required Color leaf,
    required Color leafDark,
  }) {
    final fill = Paint()..color = leaf.withValues(alpha: 0.92 * dim);
    final shade = Paint()..color = leafDark.withValues(alpha: 0.88 * dim);
    // Small stem clump.
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: Offset(base.dx, base.dy - 2.2 * scale),
          width: 2.4 * scale,
          height: 5.0 * scale,
        ),
        Radius.circular(1.2 * scale),
      ),
      Paint()..color = const Color(0xFF5A4638).withValues(alpha: 0.7 * dim),
    );

    // Frond angles — fan of palm-like leaves.
    const angles = <double>[
      -1.15,
      -0.75,
      -0.38,
      0.0,
      0.38,
      0.75,
      1.15,
    ];
    for (var i = 0; i < angles.length; i++) {
      final a = angles[i];
      final len = (16.0 + (i.isEven ? 3.0 : 0.0)) * scale;
      final width = (3.2 - a.abs() * 0.45) * scale;
      final origin = Offset(base.dx, base.dy - 4.5 * scale);
      final tip = Offset(
        origin.dx + math.sin(a) * len,
        origin.dy - math.cos(a) * len * 0.92,
      );
      final ctrl = Offset(
        origin.dx + math.sin(a) * len * 0.45 + (a >= 0 ? 1.2 : -1.2) * scale,
        origin.dy - math.cos(a) * len * 0.55,
      );
      // Leaf body as a tapered bezier ribbon.
      final side = Offset(-math.cos(a), -math.sin(a));
      final path = Path()
        ..moveTo(origin.dx + side.dx * 0.4 * scale, origin.dy + side.dy * 0.4 * scale)
        ..quadraticBezierTo(
          ctrl.dx + side.dx * width * 0.55,
          ctrl.dy + side.dy * width * 0.55,
          tip.dx,
          tip.dy,
        )
        ..quadraticBezierTo(
          ctrl.dx - side.dx * width * 0.55,
          ctrl.dy - side.dy * width * 0.55,
          origin.dx - side.dx * 0.4 * scale,
          origin.dy - side.dy * 0.4 * scale,
        )
        ..close();
      canvas.drawPath(path, i.isOdd ? shade : fill);
      // Midrib.
      canvas.drawLine(
        origin,
        tip,
        Paint()
          ..color = leafDark.withValues(alpha: 0.55 * dim)
          ..strokeWidth = 0.7 * scale
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SunArcPainter old) =>
      old.progress != progress || old.daylight != daylight;
}

/// Weather particles clipped to the oval — full vsync, paint-only.
class _WeatherFxLayer extends StatefulWidget {
  const _WeatherFxLayer({
    required this.kind,
    required this.windSpeedKmh,
    required this.windDirectionDeg,
    required this.daylight,
    required this.signal,
    required this.mist,
    required this.paper,
    required this.ink,
  });

  final WeatherFxKind kind;
  final double windSpeedKmh;
  final double windDirectionDeg;
  final bool daylight;
  final Color signal;
  final Color mist;
  final Color paper;
  final Color ink;

  @override
  State<_WeatherFxLayer> createState() => _WeatherFxLayerState();
}

class _WeatherFxLayerState extends State<_WeatherFxLayer>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  final _clock = ValueNotifier<double>(0);
  Duration? _last;
  double _t = 0;
  double _accum = 0;
  // Native desktop matches the stick figure (full vsync). Web stays capped so
  // heavy particle paint doesn't freeze browsers; low-resource softens further.
  static const _webFrameDt = 1 / 30;
  static const _lowFrameDt = 1 / 20;
  late final _WeatherFxPainter _painter = _WeatherFxPainter(clock: _clock);

  @override
  void initState() {
    super.initState();
    _painter.sync(widget);
    // Always tick — same as the boxing figure. Gating on privetLowResource
    // froze clouds/rain while the stick figure kept moving.
    _ticker = createTicker(_onTick)..start();
    privetLowResourceListenable.addListener(_onLowResourceChanged);
  }

  @override
  void didUpdateWidget(covariant _WeatherFxLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _painter.sync(widget);
    // ValueNotifier skips identical doubles — nudge so FX switches paint now.
    _t += 0.0001;
    _clock.value = _t;
  }

  void _onLowResourceChanged() {
    _accum = 0;
  }

  void _onTick(Duration elapsed) {
    final dt = _last == null
        ? 1 / 60
        : ((elapsed - _last!).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _last = elapsed;

    final budget = privetLowResource
        ? _lowFrameDt
        : (kIsWeb ? _webFrameDt : 0.0);
    if (budget > 0) {
      _accum += dt;
      if (_accum < budget) return;
      _t += _accum;
      _accum = 0;
    } else {
      // Full vsync — rain/snow/clouds stay smooth next to the stick figure.
      _t += dt;
    }
    _clock.value = _t;
  }

  @override
  void dispose() {
    privetLowResourceListenable.removeListener(_onLowResourceChanged);
    _ticker?.dispose();
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // SizedBox.expand is required: CustomPaint with no child lays out at
    // 0×0 and weather never appears (stick figure has explicit size).
    return RepaintBoundary(
      child: SizedBox.expand(
        child: CustomPaint(painter: _painter),
      ),
    );
  }
}

class _WeatherFxPainter extends CustomPainter {
  _WeatherFxPainter({required this.clock}) : super(repaint: clock);

  final ValueNotifier<double> clock;

  WeatherFxKind kind = WeatherFxKind.clear;
  double windSpeedKmh = 0;
  double windDirectionDeg = 0;
  bool daylight = true;
  Color signal = const Color(0xFFD4A017);
  Color mist = const Color(0xFF9AA3AF);
  Color paper = const Color(0xFFF4F0E8);
  Color ink = const Color(0xFF12151A);

  final Paint _p = Paint();
  final Paint _stroke = Paint()
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round;

  void sync(_WeatherFxLayer w) {
    kind = w.kind;
    windSpeedKmh = w.windSpeedKmh;
    windDirectionDeg = w.windDirectionDeg;
    daylight = w.daylight;
    signal = w.signal;
    mist = w.mist;
    paper = w.paper;
    ink = w.ink;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.save();
    canvas.clipRect(Offset.zero & size);

    // Read time HERE (not at build) — repaint listenable only re-paints.
    final t = clock.value;
    final wind = windSpeedKmh.clamp(0.0, 120.0);
    // 0 km/h → gentle crawl; ~40 → brisk; 80+ → rushing.
    // Used by clouds, rain, snow, hail, fog drift.
    final windFactor = (0.18 + wind / 36).clamp(0.18, 3.2);
    final blowRad = (windDirectionDeg + 180) * math.pi / 180;
    // Prefer east/west component; if wind is N/S, keep a readable sideways drift.
    var windX = math.sin(blowRad);
    if (windX.abs() < 0.25) {
      windX = windX >= 0 ? 0.35 : -0.35;
    }
    final tilt = (wind / 45).clamp(0.0, 1.6) * windX;

    switch (kind) {
      case WeatherFxKind.clear:
        // Bright sun alone in a clear sky.
        _sun(canvas, size, t, bright: true);
      case WeatherFxKind.cloudy:
        // Sun behind drifting clouds — they pass over and cover it.
        _sun(canvas, size, t, bright: true);
        // denser alpha so a cloud actually blacks out the disc as it crosses.
        _clouds(canvas, size, t, windFactor, windX, count: 4, dense: true);
      case WeatherFxKind.overcast:
        // No sun — closed grey ceiling.
        _clouds(
          canvas,
          size,
          t,
          windFactor * 0.9,
          windX,
          count: 6,
          dense: true,
        );
      case WeatherFxKind.drizzle:
        _clouds(canvas, size, t, windFactor, windX, count: 4, dense: false);
        _rain(
          canvas,
          size,
          t,
          tilt,
          windFactor,
          thin: true,
          density: 0.45,
        );
      case WeatherFxKind.rain:
        _clouds(canvas, size, t, windFactor, windX, count: 5, dense: true);
        _rain(
          canvas,
          size,
          t,
          tilt,
          windFactor,
          thin: false,
          density: 0.85,
        );
      case WeatherFxKind.showers:
        _clouds(
          canvas,
          size,
          t,
          windFactor * 1.1,
          windX,
          count: 5,
          dense: true,
        );
        _rain(
          canvas,
          size,
          t,
          tilt,
          windFactor,
          thin: false,
          density: 1.0,
          burst: true,
        );
      case WeatherFxKind.snow:
        _clouds(
          canvas,
          size,
          t,
          windFactor * 0.65,
          windX,
          count: 4,
          dense: false,
        );
        _snowStars(canvas, size, t, tilt, windFactor);
      case WeatherFxKind.hail:
        _clouds(canvas, size, t, windFactor, windX, count: 5, dense: true);
        _hail(canvas, size, t, tilt, windFactor);
      case WeatherFxKind.fog:
        // No sun — cool white veil eats the disc.
        _fog(canvas, size, t, windFactor, smog: false);
      case WeatherFxKind.smog:
        // Dim dirty amber sun only (drawn inside _fog) — not the bright one.
        _fog(canvas, size, t, windFactor, smog: true);
      case WeatherFxKind.thunder:
        _clouds(
          canvas,
          size,
          t,
          windFactor * 1.15,
          windX,
          count: 6,
          dense: true,
        );
        _rain(
          canvas,
          size,
          t,
          tilt,
          windFactor,
          thin: false,
          density: 0.9,
        );
        _lightning(canvas, size, t);
    }
    canvas.restore();
  }

  void _sun(Canvas canvas, Size size, double t, {required bool bright}) {
    if (!daylight) {
      // Night: soft moon only on clear/cloudy.
      final c = Offset(size.width * 0.72, size.height * 0.28);
      _p.color = paper.withValues(alpha: 0.55);
      canvas.drawCircle(c, 10, _p);
      _p.color = ink.withValues(alpha: 0.55);
      canvas.drawCircle(c + const Offset(4, -2), 9, _p);
      return;
    }
    final c = Offset(size.width * 0.78, size.height * 0.28);
    final pulse = 0.65 + 0.35 * math.sin(t * 1.2);
    // Outer glow — stronger when bright so it reads as a real sun.
    _p.color = signal.withValues(alpha: (bright ? 0.22 : 0.10) * pulse);
    canvas.drawCircle(c, bright ? 28 : 18, _p);
    _p.color = signal.withValues(alpha: (bright ? 0.18 : 0.08) * pulse);
    canvas.drawCircle(c, bright ? 18 : 12, _p);
    _p.color = signal.withValues(alpha: bright ? 0.95 : 0.7);
    canvas.drawCircle(c, bright ? 9.5 : 7.5, _p);
    _stroke
      ..color = signal.withValues(alpha: bright ? 0.55 : 0.3)
      ..strokeWidth = bright ? 2.0 : 1.4;
    for (var i = 0; i < 8; i++) {
      final a = i * math.pi / 4 + t * 0.15;
      final inner = bright ? 14.0 : 11.0;
      final outer = (bright ? 22.0 : 16.0) + 3 * pulse;
      canvas.drawLine(
        c + Offset(math.cos(a) * inner, math.sin(a) * inner),
        c + Offset(math.cos(a) * outer, math.sin(a) * outer),
        _stroke,
      );
    }
  }

  void _clouds(
    Canvas canvas,
    Size size,
    double t,
    double windFactor,
    double windX, {
    required int count,
    required bool dense,
  }) {
    final dir = windX >= 0 ? 1.0 : -1.0;
    final n = dense ? math.min(count, 5) : math.min(count, 3);
    for (var i = 0; i < n; i++) {
      // Fraction of stage width per second — calm ≈ 0.03, gale ≈ 0.20+.
      final speed =
          (0.028 + (i % 3) * 0.012) * windFactor * dir;
      final base = (0.12 + i * 0.28) % 1.0;
      final x = ((base + t * speed) % 1.4) * size.width - size.width * 0.2;
      final y = size.height * (0.22 + (i % 3) * 0.12);
      final scale = (dense ? 1.05 : 0.92) + (i % 2) * 0.1;
      _drawCloud(
        canvas,
        Offset(x, y),
        scale,
        paper.withValues(alpha: dense ? 0.20 : 0.15),
        paper.withValues(alpha: dense ? 0.42 : 0.32),
      );
    }
  }

  void _drawCloud(
    Canvas canvas,
    Offset c,
    double s,
    Color shade,
    Color lit,
  ) {
    final path = Path()
      ..addOval(Rect.fromCircle(center: c + Offset(-13 * s, 0), radius: 11 * s))
      ..addOval(Rect.fromCircle(center: c + Offset(0, -7 * s), radius: 14 * s))
      ..addOval(Rect.fromCircle(center: c + Offset(14 * s, -1 * s), radius: 10 * s))
      ..addRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: c + Offset(0, 4 * s),
            width: 48 * s,
            height: 16 * s,
          ),
          Radius.circular(9 * s),
        ),
      );
    _p.color = lit;
    canvas.drawPath(path, _p);
    _p.color = shade;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(
          center: c + Offset(0, 7 * s),
          width: 44 * s,
          height: 7 * s,
        ),
        Radius.circular(4 * s),
      ),
      _p,
    );
  }

  void _rain(
    Canvas canvas,
    Size size,
    double t,
    double tilt,
    double windFactor, {
    required bool thin,
    required double density,
    bool burst = false,
  }) {
    final n = (26 * density).round().clamp(10, 36);
    final len = thin ? 8.0 : 14.0;
    final dx = tilt * (thin ? 10.0 : 18.0);
    _stroke
      ..color = const Color(0xFF8ED4F0).withValues(alpha: thin ? 0.55 : 0.78)
      ..strokeWidth = thin ? 1.15 : 1.7;
    for (var i = 0; i < n; i++) {
      final col = ((i * 37.1) % 100) / 100;
      final phase = ((i * 19.3) % 100) / 100;
      final base = burst
          ? 1.1 + (i % 4) * 0.22
          : (thin ? 0.55 : 0.85) + (i % 5) * 0.12;
      final speed = base * windFactor;
      final fall = (phase + t * speed) % 1.2;
      final x = (col * size.width + t * dx * 3 * windFactor) % size.width;
      final y = fall * size.height;
      if (y < size.height * 0.12) continue;
      canvas.drawLine(Offset(x, y), Offset(x + dx, y + len), _stroke);
    }
  }

  /// Snow as little stars (звёздочки) — slow sway, not pellets.
  void _snowStars(
    Canvas canvas,
    Size size,
    double t,
    double tilt,
    double windFactor,
  ) {
    _stroke.strokeWidth = 1.15;
    for (var i = 0; i < 18; i++) {
      final col = ((i * 41.7) % 100) / 100;
      final phase = ((i * 23.9) % 100) / 100;
      final speed = (0.09 + (i % 4) * 0.03) * windFactor;
      final sway =
          math.sin(t * (0.7 + windFactor * 0.55) + i) * (7 + tilt.abs() * 5);
      final x =
          (col * size.width + sway + t * tilt * 10 * windFactor) % size.width;
      final y = ((phase + t * speed) % 1.15) * size.height;
      final r = 2.4 + (i % 4) * 0.7;
      final spin = t * (0.25 + windFactor * 0.2) + i * 0.7;
      _stroke.color = paper.withValues(alpha: 0.88);
      // 6-point star (3 crossed lines).
      for (var k = 0; k < 3; k++) {
        final a = spin + k * math.pi / 3;
        final dx = math.cos(a) * r;
        final dy = math.sin(a) * r;
        canvas.drawLine(
          Offset(x - dx, y - dy),
          Offset(x + dx, y + dy),
          _stroke,
        );
      }
      // Tiny bright core.
      _p.color = paper.withValues(alpha: 0.95);
      canvas.drawCircle(Offset(x, y), 0.9, _p);
    }
  }

  /// Hard ice pellets — fast diamonds with streaks. Nothing like snow stars.
  void _hail(
    Canvas canvas,
    Size size,
    double t,
    double tilt,
    double windFactor,
  ) {
    final dx = tilt * 14;
    for (var i = 0; i < 16; i++) {
      final col = ((i * 53.3) % 100) / 100;
      final phase = ((i * 29.1) % 100) / 100;
      final speed = (1.35 + (i % 5) * 0.22) * windFactor;
      final x = (col * size.width + t * dx * 4 * windFactor) % size.width;
      final y = ((phase + t * speed) % 1.2) * size.height;
      final s = 2.2 + (i % 3) * 0.85;
      // Motion streak.
      _stroke
        ..color = const Color(0xFFB8D4EA).withValues(alpha: 0.35)
        ..strokeWidth = 1.2;
      canvas.drawLine(
        Offset(x - dx * 0.2, y - 7),
        Offset(x, y - s),
        _stroke,
      );
      // Ice diamond (not a circle, not a star).
      final ice = Path()
        ..moveTo(x, y - s)
        ..lineTo(x + s * 0.75, y)
        ..lineTo(x, y + s * 0.85)
        ..lineTo(x - s * 0.75, y)
        ..close();
      _p.color = const Color(0xFFEAF4FF).withValues(alpha: 0.95);
      canvas.drawPath(ice, _p);
      _stroke
        ..color = const Color(0xFF7FA3C4).withValues(alpha: 0.85)
        ..strokeWidth = 1.0;
      canvas.drawPath(ice, _stroke);
      // Specular glint.
      _p.color = Colors.white.withValues(alpha: 0.7);
      canvas.drawCircle(Offset(x - s * 0.2, y - s * 0.25), s * 0.22, _p);
    }
  }

  /// Continuous mist veil — flat washes only (no stripes, no bubble edges).
  /// Fog = cool white air; smog = dirty brown air + weak sun.
  void _fog(
    Canvas canvas,
    Size size,
    double t,
    double windFactor, {
    required bool smog,
  }) {
    final haze = smog ? const Color(0xFFC9A66B) : const Color(0xFFDDE4EC);
    final air = smog ? const Color(0xFF3F2F18) : const Color(0xFF6E7680);
    final pace = 0.12 + windFactor * 0.14;

    // Layered full-oval washes with slow opacity pulse — reads as volume
    // without drawable "bands" or separate circle edges.
    final breathe = 0.85 + 0.15 * math.sin(t * pace * 1.6);
    _p.color = haze.withValues(alpha: (smog ? 0.18 : 0.14) * breathe);
    canvas.drawRect(Offset.zero & size, _p);

    _p.color = haze.withValues(alpha: smog ? 0.16 : 0.13);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(
          size.width * (0.5 + 0.04 * math.sin(t * pace)),
          size.height * 0.55,
        ),
        width: size.width * 1.25,
        height: size.height * 0.95,
      ),
      _p,
    );

    // Low-lying mist around the horizon / feet.
    final drift = math.sin(t * pace * 1.2) * size.width * (0.04 + 0.05 * windFactor);
    _p.color = haze.withValues(alpha: smog ? 0.20 : 0.17);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(size.width * 0.5 + drift, size.height * 0.78),
        width: size.width * 1.2,
        height: size.height * 0.55,
      ),
      _p,
    );
    _p.color = haze.withValues(alpha: smog ? 0.12 : 0.10);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(size.width * 0.35 - drift, size.height * 0.62),
        width: size.width * 0.85,
        height: size.height * 0.5,
      ),
      _p,
    );
    _p.color = haze.withValues(alpha: smog ? 0.12 : 0.10);
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(size.width * 0.7 + drift * 0.7, size.height * 0.58),
        width: size.width * 0.8,
        height: size.height * 0.48,
      ),
      _p,
    );

    if (smog) {
      _p.color = air.withValues(alpha: 0.30);
      canvas.drawRect(Offset.zero & size, _p);
      final sun = Offset(size.width * 0.7, size.height * 0.26);
      _p.color = const Color(0xFFE0B060).withValues(alpha: 0.10);
      canvas.drawCircle(sun, 32, _p);
      _p.color = const Color(0xFFE0B060).withValues(alpha: 0.18);
      canvas.drawCircle(sun, 15, _p);
      _p.color = const Color(0xFFF0C878).withValues(alpha: 0.42);
      canvas.drawCircle(sun, 5.5, _p);
    } else {
      _p.color = air.withValues(alpha: 0.10);
      canvas.drawRect(Offset.zero & size, _p);
    }
  }

  void _lightning(Canvas canvas, Size size, double t) {
    final flash = (math.sin(t * 6.8) * math.sin(t * 2.4)).clamp(0.0, 1.0);
    if (flash < 0.84) return;
    final a = ((flash - 0.84) / 0.16).clamp(0.0, 1.0);
    _p.color = paper.withValues(alpha: 0.06 + 0.2 * a);
    canvas.drawRect(Offset.zero & size, _p);
    final path = Path()
      ..moveTo(size.width * 0.55, size.height * 0.08)
      ..lineTo(size.width * 0.48, size.height * 0.32)
      ..lineTo(size.width * 0.54, size.height * 0.34)
      ..lineTo(size.width * 0.44, size.height * 0.62);
    _stroke
      ..color = signal.withValues(alpha: 0.5 + 0.45 * a)
      ..strokeWidth = 2.0
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, _stroke);
  }

  @override
  bool shouldRepaint(covariant _WeatherFxPainter old) => false;
}
