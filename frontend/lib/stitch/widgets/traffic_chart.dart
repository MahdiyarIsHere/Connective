import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme.dart';

/// Exact SVG paths from code1.html #traffic-svg (viewBox 0 0 640 120).
const _upFill =
    'M0,92 C20,56 35,56 50,82 C65,104 80,42 100,64 C120,86 135,46 155,38 C175,30 190,84 210,72 C230,60 245,34 265,58 C285,82 300,48 320,40 C340,32 355,84 375,68 C395,52 410,36 430,60 C450,84 465,42 485,46 C505,50 520,84 540,66 C560,48 575,38 595,64 C615,90 630,48 650,52 C665,56 675,78 680,74 L680,120 L0,120 Z';
const _upLine =
    'M0,92 C20,56 35,56 50,82 C65,104 80,42 100,64 C120,86 135,46 155,38 C175,30 190,84 210,72 C230,60 245,34 265,58 C285,82 300,48 320,40 C340,32 355,84 375,68 C395,52 410,36 430,60 C450,84 465,42 485,46 C505,50 520,84 540,66 C560,48 575,38 595,64 C615,90 630,48 650,52 C665,56 675,78 680,74';
const _downFill =
    'M0,108 C25,94 40,98 60,102 C80,106 95,84 115,94 C135,104 155,86 175,96 C195,106 215,80 235,90 C255,100 275,86 295,98 C315,110 335,84 355,94 C375,104 395,80 415,90 C435,100 455,86 475,98 C495,110 515,84 535,94 C555,104 575,86 595,96 C615,106 635,86 655,94 C670,98 675,102 680,98 L680,120 L0,120 Z';
const _downLine =
    'M0,108 C25,94 40,98 60,102 C80,106 95,84 115,94 C135,104 155,86 175,96 C195,106 215,80 235,90 C255,100 275,86 295,98 C315,110 335,84 355,94 C375,104 395,80 415,90 C435,100 455,86 475,98 C495,110 515,84 535,94 C555,104 575,86 595,96 C615,106 635,86 655,94 C670,98 675,102 680,98';

Path _parse(String d) {
  final path = Path();
  final tokens = RegExp(r'[MLCQZ]|-?\d*\.?\d+')
      .allMatches(d)
      .map((m) => m.group(0)!)
      .toList();
  var i = 0;
  double n() => double.parse(tokens[i++]);
  var cmd = '';
  while (i < tokens.length) {
    final tk = tokens[i];
    if (RegExp(r'^[MLCQZ]$').hasMatch(tk)) {
      cmd = tk;
      i++;
      if (cmd == 'Z') {
        path.close();
        continue;
      }
    }
    switch (cmd) {
      case 'M':
        path.moveTo(n(), n());
        cmd = 'L';
      case 'L':
        path.lineTo(n(), n());
      case 'C':
        final x1 = n(), y1 = n(), x2 = n(), y2 = n(), x = n(), y = n();
        path.cubicTo(x1, y1, x2, y2, x, y);
      case 'Q':
        final x1 = n(), y1 = n(), x = n(), y = n();
        path.quadraticBezierTo(x1, y1, x, y);
      default:
        i++;
    }
  }
  return path;
}

final _upFillPath = _parse(_upFill);
final _upLinePath = _parse(_upLine);
final _downFillPath = _parse(_downFill);
final _downLinePath = _parse(_downLine);

String _fmtRate(double bps) {
  if (bps <= 0) return '0 B/s';
  if (bps < 1024) return '${bps.round()} B/s';
  if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(1)} KB/s';
  return '${(bps / 1048576).toStringAsFixed(1)} MB/s';
}

class TrafficChart extends StatefulWidget {
  final bool connected;
  final bool live;
  final List<String> times;

  /// Live samples (bytes/sec, oldest first). Empty keeps the exact
  /// synthetic SVG waveform from the generated design.
  final List<double> upValues;
  final List<double> downValues;
  const TrafficChart(
      {super.key,
      required this.connected,
      this.live = false,
      this.times = const [],
      this.upValues = const [],
      this.downValues = const []});

  @override
  State<TrafficChart> createState() => _TrafficChartState();
}

class _TrafficChartState extends State<TrafficChart>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _last = Duration.zero;
  // Phase in seconds; advances only while connected & motion allowed.
  // Repaint-only: the painter reads this directly (no per-frame rebuild).
  final ValueNotifier<double> _phase = ValueNotifier<double>(0);

  double? _hoverX;
  String _tooltipTime = '13:20:18';
  String _tooltipVals = '↑ 1.4 MB/s · ↓ 210 KB/s';

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((elapsed) {
      final dt =
          _last == Duration.zero ? 0.0 : (elapsed - _last).inMicroseconds / 1e6;
      _last = elapsed;
      if (dt == 0) return;
      if (widget.connected && !MediaQuery.disableAnimationsOf(context)) {
        _phase.value += dt;
      }
    });
  }

  // The ticker runs ONLY while it can advance the phase (bug50):
  // disconnected or reduced-motion charts previously kept a
  // per-frame ticker alive doing nothing.
  void _syncTicker() {
    final animate =
        widget.connected && !MediaQuery.disableAnimationsOf(context);
    if (animate && !_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    } else if (!animate && _ticker.isActive) {
      _ticker.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncTicker();
  }

  @override
  void didUpdateWidget(TrafficChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  @override
  void dispose() {
    _phase.dispose();
    _ticker.dispose();
    super.dispose();
  }

  void _updateHover(double x, double width) {
    final clamped = x.clamp(0.0, width);
    final ratio = width == 0 ? 0.0 : clamped / width;
    final secOffset = (ratio * 59).round();
    final sec = (44 + secOffset) % 60;
    final min = 19 + ((44 + secOffset) / 60).floor();
    setState(() {
      _hoverX = clamped;
      _tooltipTime =
          '13:${min.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
      if (widget.live) {
        _tooltipTime = widget.times.isEmpty
            ? '00:00:00'
            : widget.times[(ratio * (widget.times.length - 1)).round()];
      }
      if (widget.connected && widget.upValues.isNotEmpty) {
        final i = (ratio * (widget.upValues.length - 1)).round();
        final di = widget.downValues.isEmpty
            ? 0
            : (ratio * (widget.downValues.length - 1)).round();
        _tooltipVals =
            '↑ ${_fmtRate(widget.upValues[i])} · ↓ ${_fmtRate(widget.downValues.isEmpty ? 0 : widget.downValues[di])}';
      } else if (widget.connected && !widget.live) {
        final upVal = (0.8 + _sin(ratio * 14) * 0.65 + 0.5).toStringAsFixed(1);
        final downVal = (140 + _cos(ratio * 11) * 75).round();
        _tooltipVals = '↑ $upVal MB/s · ↓ $downVal KB/s';
      } else {
        _tooltipVals = '↑ 0 B/s · ↓ 0 B/s';
      }
    });
  }

  double _sin(double v) {
    // dart:math sin via radians identity through flutter? use dart math directly
    return _sinImpl(v);
  }

  double _cos(double v) => _cosImpl(v);

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    // shifts are computed in the painter from _phase (repaint-only)
    final opacity = widget.connected ? 1.0 : 0.28;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        // tooltip width from text metrics (px-gutter-sm padding each side)
        final timeStyle = T.monoSm(color: context.palette.textSecondary);
        final valsStyle = T.monoSm(color: context.palette.textPrimary);
        final tp1 = TextPainter(
            text: TextSpan(text: _tooltipTime, style: timeStyle),
            textDirection: TextDirection.ltr)
          ..layout();
        final tp2 = TextPainter(
            text: TextSpan(text: _tooltipVals, style: valsStyle),
            textDirection: TextDirection.ltr)
          ..layout();
        final tooltipWidth =
            [tp1.width, tp2.width].reduce((a, b) => a > b ? a : b) + 16 + 2;
        double? tooltipLeft;
        if (_hoverX != null && width > 0) {
          final ratio = _hoverX! / width;
          // Safe at tiny widths: clamp bounds must never invert
          // (width - tooltipWidth - 4 can go negative when the chart
          // is narrower than the tooltip).
          final maxLeft = math.max(0.0, width - tooltipWidth - 4);
          final desired =
              ratio > 0.68 ? _hoverX! - tooltipWidth - 10 : _hoverX! + 10;
          tooltipLeft = desired.clamp(0.0, maxLeft);
        }
        return MouseRegion(
          cursor: SystemMouseCursors.precise,
          onHover: (e) {
            final box = context.findRenderObject() as RenderBox?;
            if (box != null) {
              _updateHover(box.globalToLocal(e.position).dx, width);
            }
          },
          onExit: (_) => setState(() => _hoverX = null),
          child: GestureDetector(
            onPanDown: (d) => _updateHover(d.localPosition.dx, width),
            onPanUpdate: (d) => _updateHover(d.localPosition.dx, width),
            child: Stack(
              fit: StackFit.expand,
              // Lines/tooltip never paint outside the plot area.
              clipBehavior: Clip.hardEdge,
              children: [
                Opacity(
                  opacity: opacity,
                  child: widget.live &&
                          (widget.upValues.length < 2 ||
                              widget.downValues.length < 2)
                      ? const SizedBox.expand()
                      : AnimatedBuilder(
                          animation: _phase,
                          builder: (context, _) => CustomPaint(
                            painter: _ChartPainter(_phase, context.palette,
                                reducedMotion: reduced,
                                upValues: widget.upValues,
                                downValues: widget.downValues),
                          ),
                        ),
                ),
                if (_hoverX != null)
                  Positioned(
                    left: _hoverX,
                    top: 0,
                    bottom: 0,
                    child: Container(
                        width: 1,
                        color: context.palette.textPrimary
                            .withValues(alpha: 0.35)),
                  ),
                if (_hoverX != null && tooltipLeft != null)
                  Positioned(
                    left: tooltipLeft,
                    top: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: C.sm, vertical: C.xs),
                      decoration: BoxDecoration(
                        color:
                            context.palette.neutralChip.withValues(alpha: 0.95),
                        borderRadius: BorderRadius.circular(C.rSm),
                        border: Border.all(
                            color: context.palette.textPrimary
                                .withValues(alpha: 0.15)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(_tooltipTime,
                              style: T.monoSm(
                                  color: context.palette.textSecondary)),
                          Text(_tooltipVals,
                              style:
                                  T.monoSm(color: context.palette.textPrimary)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

double _sinImpl(double v) {
  // local sin without importing dart:math at top (kept for clarity in formulas)
  var x = v % (2 * 3.141592653589793);
  if (x > 3.141592653589793) x -= 2 * 3.141592653589793;
  var term = x;
  var sum = x;
  for (var n = 1; n < 12; n++) {
    term *= -x * x / ((2 * n) * (2 * n + 1));
    sum += term;
  }
  return sum;
}

double _cosImpl(double v) {
  var x = v % (2 * 3.141592653589793);
  if (x > 3.141592653589793) x -= 2 * 3.141592653589793;
  if (x < -3.141592653589793) x += 2 * 3.141592653589793;
  var term = 1.0;
  var sum = 1.0;
  for (var n = 1; n < 12; n++) {
    term *= -x * x / ((2 * n - 1) * (2 * n));
    sum += term;
  }
  return sum;
}

class _ChartPainter extends CustomPainter {
  final ValueNotifier<double> phase;
  final bool reducedMotion;
  final List<double> upValues;
  final List<double> downValues;
  final ConnectiveTheme palette;
  _ChartPainter(this.phase, this.palette,
      {required this.reducedMotion,
      this.upValues = const [],
      this.downValues = const []});

  bool get _live => upValues.length >= 2 && downValues.length >= 2;

  /// Smooth line path through [values] normalized into the 640x120
  /// viewBox (y 108 at zero, 30 at peak), plus its filled variant.
  (Path, Path) _seriesPaths(List<double> values, double maxV) {
    final pts = <Offset>[
      for (var i = 0; i < values.length; i++)
        Offset(i / (values.length - 1) * 640,
            108 - (maxV <= 0 ? 0 : values[i] / maxV) * 78),
    ];
    final line = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 1; i < pts.length - 1; i++) {
      final mid = Offset(
          (pts[i].dx + pts[i + 1].dx) / 2, (pts[i].dy + pts[i + 1].dy) / 2);
      line.quadraticBezierTo(pts[i].dx, pts[i].dy, mid.dx, mid.dy);
    }
    line.lineTo(pts.last.dx, pts.last.dy);
    final fill = Path.from(line)
      ..lineTo(pts.last.dx, 120)
      ..lineTo(0, 120)
      ..close();
    return (fill, line);
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    // viewBox 0 0 640 120, preserveAspectRatio="none". Clip to the
    // viewBox: the synthetic design paths run to x=680 and shift
    // sideways while animating — none of that may leave the plot.
    canvas.scale(size.width / 640, size.height / 120);
    canvas.clipRect(const Rect.fromLTWH(0, 0, 640, 120));

    void dashedLine(double y) {
      final p = Paint()
        ..color = palette.border
        ..strokeWidth = 1;
      var x = 0.0;
      while (x < 640) {
        canvas.drawLine(Offset(x, y), Offset(x + 3, y), p);
        x += 6;
      }
    }

    final p = phase.value;
    final upShift = reducedMotion ? 0.0 : -((p % 3.5) / 3.5) * 40;
    final downShift = reducedMotion ? 0.0 : -((p % 4.5) / 4.5) * 40;

    dashedLine(16);
    dashedLine(60);
    dashedLine(104);

    void wave(Path fill, Path line, double shift, Color color,
        double fillOpacity, double strokeWidth) {
      canvas.save();
      canvas.translate(shift, 0);
      canvas.drawPath(
          fill, Paint()..color = color.withValues(alpha: fillOpacity * .3));
      canvas.drawPath(
          line,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = strokeWidth
            ..color = color);
      canvas.restore();
    }

    if (_live) {
      var maxV = 1.0;
      for (final v in upValues) {
        if (v > maxV) maxV = v;
      }
      for (final v in downValues) {
        if (v > maxV) maxV = v;
      }
      final (upFill, upLine) = _seriesPaths(upValues, maxV);
      final (downFill, downLine) = _seriesPaths(downValues, maxV);
      wave(upFill, upLine, 0, palette.chartUp, 0.3, 2);
      wave(downFill, downLine, 0, palette.chartDown, 0.25, 1.75);
    } else {
      wave(_upFillPath, _upLinePath, upShift, palette.chartUp, 0.3, 2);
      wave(_downFillPath, _downLinePath, downShift, palette.chartDown, 0.25,
          1.75);
    }
    canvas.restore();
  }

  static bool _seriesChanged(List<double> a, List<double> b) {
    if (identical(a, b)) return false;
    if (a.length != b.length) return true;
    if (a.isEmpty) return false;
    return a.first != b.first || a.last != b.last;
  }

  @override
  bool shouldRepaint(_ChartPainter old) =>
      old.palette != palette ||
      old.phase != phase ||
      old.reducedMotion != reducedMotion ||
      _seriesChanged(old.upValues, upValues) ||
      _seriesChanged(old.downValues, downValues);
}
