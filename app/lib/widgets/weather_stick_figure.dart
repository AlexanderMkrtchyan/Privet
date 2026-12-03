import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

/// Habitation boxing stick figure (DWPose loop from `box_poses.json`).
class WeatherStickFigure extends StatefulWidget {
  const WeatherStickFigure({
    super.key,
    this.color,
    this.height = 64,
    this.width = 40,
  });

  final Color? color;
  final double height;
  final double width;

  @override
  State<WeatherStickFigure> createState() => _WeatherStickFigureState();
}

class _WeatherStickFigureState extends State<WeatherStickFigure>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  final _clock = ValueNotifier<double>(0);
  Duration? _last;
  double _poseClock = 0;
  _DwPosePainter? _painter;

  @override
  void initState() {
    super.initState();
    BoxPoses.load().then((frames) {
      if (!mounted || frames.isEmpty) return;
      _painter = _DwPosePainter(
        color: widget.color ?? const Color(0xFFF4F0E8),
        frames: frames,
        clock: _clock,
      );
      setState(() {});
      _ticker = createTicker(_onTick)..start();
    });
  }

  @override
  void didUpdateWidget(covariant WeatherStickFigure oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_painter != null && oldWidget.color != widget.color) {
      _painter!.color = widget.color ?? const Color(0xFFF4F0E8);
    }
  }

  void _onTick(Duration elapsed) {
    final dt = _last == null
        ? 1 / 60
        : ((elapsed - _last!).inMicroseconds / 1e6).clamp(0.0, 0.05);
    _last = elapsed;
    // Full-rate clock; painter samples the 30fps DWPose loop with lerp.
    _poseClock += dt;
    _clock.value = _poseClock;
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final painter = _painter;
    if (painter == null) {
      return SizedBox(width: widget.width, height: widget.height);
    }
    return SizedBox(
      width: widget.width,
      height: widget.height,
      child: RepaintBoundary(
        child: CustomPaint(painter: painter),
      ),
    );
  }
}

/// Cached DWPose frames from Habitation's boxing clip.
class BoxPoses {
  BoxPoses._();
  static List<List<Offset>>? _frames;
  static Future<List<List<Offset>>>? _loading;

  static Future<List<List<Offset>>> load() {
    if (_frames != null) return Future.value(_frames!);
    return _loading ??= () async {
      final raw = await rootBundle.loadString('assets/data/box_poses.json');
      final list = jsonDecode(raw) as List<dynamic>;
      final rawFrames = [
        for (final frame in list)
          [
            for (final p in (frame as List<dynamic>))
              Offset((p as List<dynamic>)[0].toDouble(), p[1].toDouble()),
          ],
      ];
      _frames = _smoothLoop(rawFrames, joints: const {0, 14, 15, 16, 17});
      return _frames!;
    }();
  }

  static List<List<Offset>> _smoothLoop(
    List<List<Offset>> src, {
    Set<int>? joints,
  }) {
    if (src.length < 3) return src;
    final n = src.length;
    final out = <List<Offset>>[];
    for (var i = 0; i < n; i++) {
      final a = src[(i - 1 + n) % n];
      final b = src[i];
      final c = src[(i + 1) % n];
      out.add([
        for (var j = 0; j < b.length; j++)
          if (joints != null && !joints.contains(j))
            b[j]
          else
            Offset(
              (a[j].dx + 2 * b[j].dx + c[j].dx) / 4,
              (a[j].dy + 2 * b[j].dy + c[j].dy) / 4,
            ),
      ]);
    }
    return out;
  }
}

class _DwPosePainter extends CustomPainter {
  _DwPosePainter({
    required this.color,
    required this.frames,
    required this.clock,
  }) : super(repaint: clock);

  Color color;
  final List<List<Offset>> frames;
  final ValueNotifier<double> clock;

  final List<Offset> _lerp = <Offset>[];
  final List<Offset> _mapped = <Offset>[];
  final Paint _stroke = Paint()
    ..strokeWidth = 2.4
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..style = PaintingStyle.stroke;
  final Paint _fill = Paint();
  final Paint _shadow = Paint();

  @override
  void paint(Canvas canvas, Size size) {
    final n = frames.length;
    if (n == 0) return;
    final t = clock.value * 30;
    final i0 = t.floor() % n;
    final i1 = (i0 + 1) % n;
    final u = t - t.floorToDouble();
    final a = frames[i0];
    final b = frames[i1];
    final jn = math.min(a.length, b.length);
    if (jn < 14) return;

    if (_lerp.length != jn) {
      _lerp
        ..clear()
        ..addAll(List<Offset>.filled(jn, Offset.zero));
      _mapped
        ..clear()
        ..addAll(List<Offset>.filled(jn, Offset.zero));
    }
    for (var i = 0; i < jn; i++) {
      _lerp[i] = Offset.lerp(a[i], b[i], u)!;
    }

    final sx = size.width / 48;
    final sy = size.height / 84;
    final s = math.min(sx, sy);
    // Map joints, then plant ankles on the bottom edge (ground oval).
    for (var i = 0; i < jn; i++) {
      final p = _lerp[i];
      _mapped[i] = Offset((48 - p.dx) * sx, p.dy * sy);
    }
    var footY = 0.0;
    for (final i in const [10, 13]) {
      if (i < jn) footY = math.max(footY, _mapped[i].dy);
    }
    final lift = size.height - 2.5 - footY;
    if (lift.abs() > 0.01) {
      for (var i = 0; i < jn; i++) {
        _mapped[i] = _mapped[i].translate(0, lift);
      }
      footY += lift;
    }
    final f = _mapped;

    _stroke.color = color;
    _fill.color = color;
    _shadow.color = color.withValues(alpha: 0.34);

    Offset mid(Offset x, Offset y) =>
        Offset((x.dx + y.dx) / 2, (x.dy + y.dy) / 2);
    final hip = mid(f[8], f[11]);
    // Ground contact oval under the feet.
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(size.width / 2, size.height - 1.2),
        width: 22 * sx,
        height: 5.5 * sy,
      ),
      _shadow,
    );

    void line(Offset x, Offset y) => canvas.drawLine(x, y, _stroke);
    void poly(int a0, int a1, int a2) {
      final path = Path()
        ..moveTo(f[a0].dx, f[a0].dy)
        ..lineTo(f[a1].dx, f[a1].dy)
        ..lineTo(f[a2].dx, f[a2].dy);
      canvas.drawPath(path, _stroke);
    }

    poly(8, 9, 10);
    poly(11, 12, 13);
    line(f[8], f[11]);
    line(f[1], hip);
    line(f[2], f[5]);
    poly(2, 3, 4);
    poly(5, 6, 7);

    canvas.drawCircle(f[4], 1.55 * s, _fill);
    canvas.drawCircle(f[7], 1.55 * s, _fill);

    final neck = f[1];
    final dx = f[0].dx - neck.dx;
    final dy = f[0].dy - neck.dy;
    final len = math.sqrt(dx * dx + dy * dy);
    final safe = len < 0.001 ? 1.0 : len;
    final d = math.min(4.3 * s, safe);
    final head = Offset(neck.dx + dx / safe * d, neck.dy + dy / safe * d);
    canvas.drawCircle(head, 3.55 * s, _fill);
  }

  @override
  bool shouldRepaint(covariant _DwPosePainter old) =>
      old.color != color || old.frames != frames || old.clock != clock;
}
