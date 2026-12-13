import 'dart:async';
import 'dart:math' as math;

import 'dart:ui' as dartui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme.dart';
import 'robot.dart' show ToolboxPainter, drawStrokePath;

/// Faithful port of initRoamingRobot() from code1.html (script 2).
/// Same lines, timings, speeds, colours and state machine:
/// idle -> roam -> (click) scared -> flee -> dropping -> idle,
/// with paint dabs, water splash, toolbox beats and the whew/whoosh
/// reaction back inside the dial.

const _paintColors = ['#34D399', '#7DD3FC', '#93C5FD', '#FCA5A5', '#FBBF24'];
const _paintLines = [
  '🎨 art time!',
  '✨ masterpiece!',
  '👀 don’t look!',
  '🖌️ swoosh~'
];
const _wanderLines = [
  '🚶 just exploring...',
  '👀 nice latency!',
  '🎵 doodoodoo~',
  '👋 hi there!'
];

Color _hex(String h) => Color(int.parse('FF${h.substring(1)}', radix: 16));

class _Stroke {
  final Path path;
  final Color color;
  final double width;
  _Stroke(this.path, this.color, this.width);
}

class _Dot {
  final Offset c;
  final double r;
  final Color color;
  _Dot(this.c, this.r, this.color);
}

class _Drop {
  final Offset from;
  final Offset to;
  final double r;
  final Color color;
  final double t0; // animT at spawn
  _Drop(this.from, this.to, this.r, this.color, this.t0);
}

enum _Mode { idle, roam, scared, flee, dropping }

class RoamingRobotOverlay extends StatefulWidget {
  /// Key of the dial (#vpn-robot) for home position.
  final GlobalKey dialKey;

  /// Keys of the bento panels by bento-id ('connection','traffic',...).
  final Map<String, GlobalKey> panelKeys;

  /// dialWrap opacity toggle (setOpacity 0 while escaped).
  final ValueChanged<bool> onDialHidden;

  /// Toolbox visibility + lid angle (-36deg while open).
  final void Function(bool open, double lidDeg) onToolbox;

  /// Dial speech bubble + sweat after return ('whew! 💦' -> 'whoosh~').
  final void Function(String? bubble, bool sweat) onDialReaction;

  const RoamingRobotOverlay({
    super.key,
    required this.dialKey,
    required this.panelKeys,
    required this.onDialHidden,
    required this.onToolbox,
    required this.onDialReaction,
  });

  @override
  State<RoamingRobotOverlay> createState() => RoamingRobotOverlayState();
}

class RoamingRobotOverlayState extends State<RoamingRobotOverlay>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final math.Random _rng = math.Random();
  late final Ticker _ticker;
  Duration _last = Duration.zero;
  Timer? _autoTimer;
  bool _appVisible = true;

  _Mode _mode = _Mode.idle;
  bool _paint = true; // escapeActivity paint=true wander=false
  double _rx = 0, _ry = 0, _homeX = 0, _homeY = 0;
  double _wpX = 0, _wpY = 0, _lastPaintX = 0, _lastPaintY = 0;
  double _animT = 0;
  int _lineIdx = 0;
  Size _size = Size.zero;

  String _bubble = '';
  bool _bubbleVisible = false;

  // limbs grow/drop animation (CSS transitions in JS: 320ms transform, 240ms opacity)
  double _limbScale = 1;
  double _limbOpacity = 1;
  double _limbDx = 0, _limbDy = 0;
  double _limbTargetScale = 1;
  double _limbTargetOpacity = 1;
  double _limbTargetDx = 0, _limbTargetDy = 0;

  double _brushOpacity = 0;
  double _brushAngle = -25;
  Offset _brushPos = const Offset(60, -18);
  double _bucketOpacity = 0;
  double _bucketAngle = 20;
  Offset _bucketPos = const Offset(56, -34);

  double _pupilR = 5;
  String _mouthD = 'M-9 -102 Q0 -95 9 -102';
  String _armLd = 'M-42 -58 Q-68 -36 -58 -14';
  String _armRd = 'M42 -58 Q68 -36 58 -14';
  Offset _handL = const Offset(-58, -14);
  Offset _handR = const Offset(58, -14);
  double _legLcy = -4, _legRcy = -4;
  double _bodyBob = 0, _bodyTilt = 0, _bodyShake = 0, _bodyY = 300;
  bool _bodyScaleSweat = false;
  double _eyesX = 0;

  final List<Object> _paintNodes =
      []; // _Stroke | _Dot, capped at 48 like the DOM
  final List<_Drop> _drops = [];
  double _paintOpacity = 1;
  double _splashAt = -1;

  // pending timed beats, drained in tick
  final List<(double, VoidCallback)> _beats = [];

  // toolbox hide sequence
  double _toolboxHide1At = -1;
  double _toolboxHide2At = -1;

  void _beat(double delay, VoidCallback cb) => _beats.add((_animT + delay, cb));

  void _openToolboxBriefly() {
    _toolboxHide1At = _animT + 0.620;
    _toolboxHide2At = -1;
    widget.onToolbox(true, -36);
  }

  Offset _toLocal(Offset global) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null) return global;
    return box.globalToLocal(global);
  }

  Rect? _panelRect(String id) {
    final ctx = widget.panelKeys[id]?.currentContext;
    final box = ctx?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    final tl = _toLocal(box.localToGlobal(Offset.zero));
    return tl & box.size;
  }

  Offset _dialCenter() {
    final box = widget.dialKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return const Offset(100, 100);
    final tl = _toLocal(box.localToGlobal(Offset.zero));
    return Offset(
        tl.dx + box.size.width / 2 - 48, tl.dy + box.size.height / 2 - 48);
  }

  void _pickWaypoint() {
    Rect box;
    if (!_paint) {
      final ids = widget.panelKeys.keys.toList()..shuffle(_rng);
      Rect? picked;
      for (final id in ids) {
        picked = _panelRect(id);
        if (picked != null) break;
      }
      box = picked ??
          _panelRect('connection') ??
          Rect.fromLTWH(100, 100, 460, 320);
    } else {
      box = _panelRect('connection') ?? Rect.fromLTWH(100, 100, 460, 320);
    }
    final minX = math.max(80.0, box.left + 80);
    final maxX = math.min(_size.width - 120, box.left + box.width - 96);
    final minY = math.max(80.0, box.top + 28);
    final maxY = math.min(_size.height - 120, box.top + box.height - 96);
    _wpX = minX + _rng.nextDouble() * math.max(40.0, maxX - minX);
    _wpY = minY + _rng.nextDouble() * math.max(40.0, maxY - minY);
  }

  void _addPaintDab(double x, double y) {
    final color = _hex(_paintColors[_rng.nextInt(_paintColors.length)]);
    final cx = (_lastPaintX + x) / 2 + (_rng.nextDouble() - 0.5) * 18;
    final cy = (_lastPaintY + y) / 2 + (_rng.nextDouble() - 0.5) * 18;
    final path = Path()
      ..moveTo(_lastPaintX, _lastPaintY)
      ..quadraticBezierTo(cx, cy, x, y);
    _paintNodes.add(
        _Stroke(path, color.withValues(alpha: .82), 3 + _rng.nextDouble() * 4));
    if (_rng.nextDouble() < 0.35) {
      _paintNodes.add(_Dot(
        Offset(x + (_rng.nextDouble() - 0.5) * 20,
            y + (_rng.nextDouble() - 0.5) * 20),
        2 + _rng.nextDouble() * 3.5,
        color.withValues(alpha: .78),
      ));
    }
    while (_paintNodes.length > 48) {
      _paintNodes.removeAt(0);
    }
  }

  void _spawnWaterSplash(double ox, double oy) {
    _drops.clear();
    for (var i = 0; i < 16; i++) {
      final angle = _rng.nextDouble() * math.pi * 2;
      final dist = 28 + _rng.nextDouble() * 110;
      _drops.add(_Drop(
        Offset(ox, oy),
        Offset(ox + math.cos(angle) * dist, oy + math.sin(angle) * dist + 14),
        4 + _rng.nextDouble() * 7,
        _hex(i % 2 == 0 ? '#7DD3FC' : '#38BDF8'),
        _animT,
      ));
    }
    _splashAt = _animT;
    _beat(0.420, () {
      _paintNodes.clear();
      _paintOpacity = 1;
      _drops.clear();
      _splashAt = -1;
    });
  }

  /// JS window.triggerRobotEscape(forcedActivity?)
  void triggerEscape([String? forced]) {
    if (_mode != _Mode.idle) return;
    _paint = forced != null ? forced == 'paint' : _rng.nextDouble() < 0.55;
    final c = _dialCenter();
    _homeX = c.dx;
    _homeY = c.dy;
    _rx = c.dx;
    _ry = c.dy;
    _lastPaintX = _rx + 68;
    _lastPaintY = _ry + 48;
    _pickWaypoint();
    _mode = _Mode.roam;
    _animT = 0;
    _lineIdx = 0;
    _beats.clear();

    widget.onDialHidden(true);
    _brushOpacity = _paint ? 1 : 0;
    _bucketOpacity = 0;
    _bubble = '🦾 arms & legs!';
    _bubbleVisible = true;
    _mouthD = 'M-9 -102 Q0 -94 9 -102';
    _pupilR = 5;

    _limbScale = 0.05;
    _limbOpacity = 0;
    _limbDx = 0;
    _limbDy = 0;
    _limbTargetScale = 1;
    _limbTargetOpacity = 1;
    _limbTargetDx = 0;
    _limbTargetDy = 0;
    _beat(0.016, _openToolboxBriefly);
    _beat(0.900, () {
      if (_mode == _Mode.roam) {
        _bubble = (_paint ? _paintLines : _wanderLines)[0];
      }
    });
    if (mounted) setState(() {});
  }

  void _catchRobot() {
    if (_mode != _Mode.roam) return;
    _mode = _Mode.scared;
    _brushOpacity = 0;
    _bubble = '😱 EEK!';
    _mouthD = 'M-7 -100 Q0 -90 7 -100 Q0 -110 -7 -100';
    _pupilR = 2.4;
    _armLd = 'M-42 -58 Q-70 -96 -54 -116';
    _handL = const Offset(-54, -116);
    _armRd = 'M42 -58 Q70 -96 54 -116';
    _handR = const Offset(54, -116);
    if (_paint) {
      _bucketOpacity = 1;
      _bucketPos = const Offset(54, -40);
      _bucketAngle = -10;
      _beat(0.260, () {
        _bucketPos = const Offset(66, -28);
        _bucketAngle = 68;
        _bubble = '💦 splash!';
        _spawnWaterSplash(_rx + 60, _ry + 48);
        _beat(0.360, _startFlee);
      });
    } else {
      _beat(0.280, _startFlee);
    }
  }

  void _startFlee() {
    _bucketOpacity = 0;
    _armLd = 'M-42 -58 Q-68 -36 -58 -14';
    _handL = const Offset(-58, -14);
    _armRd = 'M42 -58 Q68 -36 58 -14';
    _handR = const Offset(58, -14);
    _bubble = '💨 gotta go!';
    _mode = _Mode.flee;
  }

  void _finishReturn() {
    _mode = _Mode.dropping;
    _openToolboxBriefly();
    _bubble = '🧰 into toolbox!';
    _limbTargetDx = 38;
    _limbTargetDy = 34;
    _limbTargetScale = 0.05;
    _limbTargetOpacity = 0;
    _beat(0.340, () {
      _mode = _Mode.idle;
      _bubbleVisible = false;
      widget.onDialHidden(false);
      widget.onDialReaction('whew! 💦', true);
      _beat(0.950, () => widget.onDialReaction('whoosh~', false));
      _beat(2.100, () => widget.onDialReaction(null, false));
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ticker = createTicker((elapsed) {
      final dt = _last == Duration.zero
          ? 0.016
          : (elapsed - _last).inMicroseconds / 1e6;
      _last = elapsed;
      if (_mode == _Mode.idle && _paintNodes.isEmpty && _drops.isEmpty) return;
      _tick(math.min(dt, 0.05));
      if (mounted) setState(() {});
    });
    _ticker.start();
    // JS: setInterval 300000 -> triggerEscape() when idle and document visible
    _autoTimer = Timer.periodic(const Duration(seconds: 300), (_) {
      if (_mode == _Mode.idle && _appVisible) triggerEscape();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appVisible = state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
  }

  void _tick(double dt) {
    _animT += dt;

    // beats
    final due = _beats.where((b) => b.$1 <= _animT).toList();
    _beats.removeWhere((b) => b.$1 <= _animT);
    for (final b in due) {
      b.$2();
    }

    // toolbox hide sequence
    if (_toolboxHide2At > 0 && _animT >= _toolboxHide2At) {
      _toolboxHide2At = -1;
      _toolboxHide1At = -1;
      widget.onToolbox(false, 0);
    } else if (_toolboxHide1At > 0 && _animT >= _toolboxHide1At) {
      _toolboxHide1At = -1;
      _toolboxHide2At = _animT + 0.160;
      widget.onToolbox(
          true, 0); // lid closes, box fades/scales out (parent animates)
    }

    // limbs transition (320ms transform cubic-bezier(0.2,0,0,1), 240ms opacity)
    const k = 0.32;
    _limbScale += (_limbTargetScale - _limbScale) * k;
    _limbDx += (_limbTargetDx - _limbDx) * k;
    _limbDy += (_limbTargetDy - _limbDy) * k;
    _limbOpacity += (_limbTargetOpacity - _limbOpacity) * 0.42;

    // splash fade of paint layer (380ms)
    if (_splashAt > 0) {
      final u = (_animT - _splashAt) / 0.38;
      _paintOpacity = u >= 1 ? 0 : 1 - u * u * (3 - 2 * u);
    }

    switch (_mode) {
      case _Mode.roam:
        final dx = _wpX - _rx;
        final dy = _wpY - _ry;
        final dist = math.sqrt(dx * dx + dy * dy);
        if (dist < 10) {
          _pickWaypoint();
          final lines = _paint ? _paintLines : _wanderLines;
          _lineIdx = (_lineIdx + 1) % lines.length;
          _bubble = lines[_lineIdx];
        } else {
          final speed = _paint ? 78.0 : 92.0;
          _rx += (dx / dist) * speed * dt;
          _ry += (dy / dist) * speed * dt;
        }
        if (_paint) {
          final bx = _rx + 68;
          final by = _ry + 48 + math.sin(_animT * 10) * 6;
          if (math.sqrt((bx - _lastPaintX) * (bx - _lastPaintX) +
                  (by - _lastPaintY) * (by - _lastPaintY)) >
              12) {
            _addPaintDab(bx, by);
            _lastPaintX = bx;
            _lastPaintY = by;
          }
          _brushPos = const Offset(62, -22);
          _brushAngle = -22 + math.sin(_animT * 12) * 24;
        }
        _bodyBob = math.sin(_animT * 9).abs() * 7;
        _bodyTilt = math.sin(_animT * 9) * 6;
        _bodyY = 300 - _bodyBob;
        _bodyShake = 0;
        _bodyScaleSweat = false;
        _legLcy = -4 - math.max(0, math.sin(_animT * 9)) * 8;
        _legRcy = -4 - math.max(0, -math.sin(_animT * 9)) * 8;
        _eyesX = math.sin(_animT * 2.5) * 4;
      case _Mode.scared:
        _bodyShake = math.sin(_animT * 55) * 5;
        _bodyY = 292;
        _bodyScaleSweat = true;
      case _Mode.flee:
        final c = _dialCenter();
        _homeX = c.dx;
        _homeY = c.dy;
        final dx = _homeX - _rx;
        final dy = _homeY - _ry;
        final dist = math.sqrt(dx * dx + dy * dy);
        if (dist < 14) {
          _finishReturn();
          return;
        }
        _rx += (dx / dist) * 520 * dt;
        _ry += (dy / dist) * 520 * dt;
        final lean = dx < 0 ? -14.0 : 14.0;
        _bodyTilt = lean;
        _bodyBob = math.sin(_animT * 26).abs() * 9;
        _bodyY = 300 - _bodyBob;
        _legLcy = -4 - math.max(0, math.sin(_animT * 26)) * 12;
        _legRcy = -4 - math.max(0, -math.sin(_animT * 26)) * 12;
      case _Mode.dropping:
      case _Mode.idle:
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _autoTimer?.cancel();
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        _size = constraints.biggest;
        if (_mode == _Mode.idle && _paintNodes.isEmpty && _drops.isEmpty) {
          return const SizedBox.shrink();
        }
        return Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: [
            if (_paintNodes.isNotEmpty || _drops.isNotEmpty)
              CustomPaint(
                  painter: _PaintPainter(
                      _paintNodes, _drops, _paintOpacity, _animT - 0)),
            Positioned(
              left: _rx,
              top: _ry,
              width: 96,
              height: 96,
              child: GestureDetector(
                onTap: _catchRobot,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      if (_bubbleVisible)
                        Positioned(
                          top: -28,
                          left: 0,
                          right: 0,
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 2),
                              decoration: BoxDecoration(
                                color: context.palette.neutralChip
                                    .withValues(alpha: 0.95),
                                borderRadius: BorderRadius.circular(C.rDefault),
                                border: Border.all(
                                    color: context.palette.accent
                                        .withValues(alpha: 0.45)),
                                boxShadow: const [
                                  BoxShadow(
                                      color: Color(0x66000000),
                                      blurRadius: 8,
                                      offset: Offset(0, 4))
                                ],
                              ),
                              child: Text(_bubble,
                                  style: T.monoSm(
                                      color: context.palette.textPrimary)),
                            ),
                          ),
                        ),
                      CustomPaint(
                        size: const Size(96, 96),
                        painter: _RoamPainter(
                          bobY: _bodyY,
                          tilt: _bodyTilt,
                          shake: _bodyShake,
                          sweatScale: _bodyScaleSweat,
                          limbScale: _limbScale,
                          limbOpacity: _limbOpacity,
                          limbDx: _limbDx,
                          limbDy: _limbDy,
                          legLcy: _legLcy,
                          legRcy: _legRcy,
                          armLd: _armLd,
                          armRd: _armRd,
                          handL: _handL,
                          handR: _handR,
                          brushOpacity: _brushOpacity,
                          brushPos: _brushPos,
                          brushAngle: _brushAngle,
                          bucketOpacity: _bucketOpacity,
                          bucketPos: _bucketPos,
                          bucketAngle: _bucketAngle,
                          pupilR: _pupilR,
                          mouthD: _mouthD,
                          eyesX: _eyesX,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _PaintPainter extends CustomPainter {
  final List<Object> nodes;
  final List<_Drop> drops;
  final double opacity;
  final double animT;
  _PaintPainter(this.nodes, this.drops, this.opacity, this.animT);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(1);
    canvas.translate(0, 0);
    final paintLayerOpacity = opacity;
    for (final n in nodes) {
      if (n is _Stroke) {
        canvas.drawPath(
            n.path,
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = n.width
              ..strokeCap = StrokeCap.round
              ..color =
                  n.color.withValues(alpha: n.color.a * paintLayerOpacity));
      } else if (n is _Dot) {
        canvas.drawCircle(
            n.c,
            n.r,
            Paint()
              ..color =
                  n.color.withValues(alpha: n.color.a * paintLayerOpacity));
      }
    }
    for (final d in drops) {
      final u = ((animT - d.t0) / 0.42).clamp(0.0, 1.0);
      final ease = 1 - math.pow(1 - u, 3);
      final pos = Offset.lerp(d.from, d.to, ease.toDouble())!;
      canvas.drawCircle(
          pos, d.r, Paint()..color = d.color.withValues(alpha: 0.85 * (1 - u)));
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_PaintPainter old) => true;
}

class _RoamPainter extends CustomPainter {
  final double bobY, tilt, shake;
  final bool sweatScale;
  final double limbScale, limbOpacity, limbDx, limbDy;
  final double legLcy, legRcy;
  final String armLd, armRd;
  final Offset handL, handR;
  final double brushOpacity, brushAngle;
  final Offset brushPos;
  final double bucketOpacity, bucketAngle;
  final Offset bucketPos;
  final double pupilR;
  final String mouthD;
  final double eyesX;

  _RoamPainter({
    required this.bobY,
    required this.tilt,
    required this.shake,
    required this.sweatScale,
    required this.limbScale,
    required this.limbOpacity,
    required this.limbDx,
    required this.limbDy,
    required this.legLcy,
    required this.legRcy,
    required this.armLd,
    required this.armRd,
    required this.handL,
    required this.handR,
    required this.brushOpacity,
    required this.brushAngle,
    required this.brushPos,
    required this.bucketOpacity,
    required this.bucketAngle,
    required this.bucketPos,
    required this.pupilR,
    required this.mouthD,
    required this.eyesX,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(size.width / 270, size.height / 250);
    final ox = (size.width - 270 * scale) / 2;
    final oy = (size.height - 250 * scale) / 2;
    canvas.translate(ox, oy);
    canvas.scale(scale);
    canvas.translate(-65, -82);

    Shader linear(Offset a, Offset b, List<Color> colors,
            [List<double>? stops]) =>
        dartui.Gradient.linear(
            a,
            b,
            colors,
            stops ??
                List<double>.generate(
                    colors.length, (i) => i / (colors.length - 1)));
    final bodyPaint = Paint()
      ..shader = linear(
          const Offset(-62, -180),
          const Offset(62, -56),
          const [Color(0xFF43464C), Color(0xFF232529), Color(0xFF121315)],
          const [0, .5, 1]);

    // shadow ellipse (200,304) rx46
    canvas.drawOval(
        Rect.fromCenter(center: const Offset(200, 304), width: 92, height: 16),
        Paint()
          ..shader = dartui.Gradient.radial(const Offset(200, 304), 46,
              const [Color(0xA6000000), Color(0x00000000)]));

    // rr-body transform
    canvas.save();
    if (sweatScale) {
      canvas.translate(200 + shake, 292);
      canvas.scale(1.04, 0.96);
    } else {
      canvas.translate(200 + shake, bobY);
      canvas.translate(0, -30);
      canvas.rotate(tilt * math.pi / 180);
      canvas.translate(0, 30);
    }

    // limbs (transform-origin 0 -30)
    canvas.saveLayer(
        null,
        Paint()
          ..color =
              Color(0xFFFFFFFF).withValues(alpha: limbOpacity.clamp(0, 1)));
    canvas.translate(limbDx, limbDy);
    canvas.translate(0, -30);
    canvas.scale(limbScale);
    canvas.translate(0, 30);
    // legs
    for (final entry in [(-18.0, legLcy), (18.0, legRcy)]) {
      canvas.drawOval(
          Rect.fromCenter(
              center: Offset(entry.$1, entry.$2), width: 20, height: 12),
          Paint()..color = const Color(0xFF232529));
      canvas.drawOval(
          Rect.fromCenter(
              center: Offset(entry.$1, entry.$2), width: 20, height: 12),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2
            ..color = const Color(0xFF08080A));
    }
    // arms + hands
    drawStrokePath(canvas, _svgPath(armLd), const Color(0xFF2A2C31), 9);
    canvas.drawCircle(handL, 7, bodyPaint);
    canvas.drawCircle(
        handL,
        7,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0xFF08080A));
    drawStrokePath(canvas, _svgPath(armRd), const Color(0xFF2A2C31), 9);
    canvas.drawCircle(handR, 7, bodyPaint);
    canvas.drawCircle(
        handR,
        7,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0xFF08080A));
    canvas.restore();

    // brush
    if (brushOpacity > 0) {
      canvas.saveLayer(null,
          Paint()..color = Color(0xFFFFFFFF).withValues(alpha: brushOpacity));
      canvas.translate(brushPos.dx, brushPos.dy);
      canvas.rotate(brushAngle * math.pi / 180);
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              const Rect.fromLTWH(-3, -34, 6, 32), const Radius.circular(2)),
          Paint()..color = const Color(0xFFD97706));
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              const Rect.fromLTWH(-3, -34, 6, 32), const Radius.circular(2)),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2
            ..color = const Color(0xFF08080A));
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              const Rect.fromLTWH(-4, -42, 8, 9), const Radius.circular(1)),
          Paint()..color = const Color(0xFF94A3B8));
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              const Rect.fromLTWH(-4, -42, 8, 9), const Radius.circular(1)),
          Paint()
            ..style = PaintingStyle.stroke
            ..color = const Color(0xFF08080A));
      canvas.drawPath(_svgPath('M-5 -42 Q0 -58 5 -42 Z'),
          Paint()..color = const Color(0xFF34D399));
      canvas.drawPath(
          _svgPath('M-5 -42 Q0 -58 5 -42 Z'),
          Paint()
            ..style = PaintingStyle.stroke
            ..color = const Color(0xFF08080A));
      canvas.restore();
    }

    // bucket
    if (bucketOpacity > 0) {
      canvas.saveLayer(null,
          Paint()..color = Color(0xFFFFFFFF).withValues(alpha: bucketOpacity));
      canvas.translate(bucketPos.dx, bucketPos.dy);
      canvas.rotate(bucketAngle * math.pi / 180);
      canvas.drawPath(_svgPath('M-14 -14 L14 -14 L10 12 L-10 12 Z'),
          Paint()..color = const Color(0xFF94A3B8));
      canvas.drawPath(
          _svgPath('M-14 -14 L14 -14 L10 12 L-10 12 Z'),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.6
            ..color = const Color(0xFF0F172A));
      canvas.drawOval(
          Rect.fromCenter(center: const Offset(0, -14), width: 28, height: 8),
          Paint()..color = const Color(0xFF38BDF8));
      canvas.drawOval(
          Rect.fromCenter(center: const Offset(0, -14), width: 28, height: 8),
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.4
            ..color = const Color(0xFF0F172A));
      drawStrokePath(canvas, _svgPath('M-12 -14 Q0 -28 12 -14'),
          const Color(0xFFCBD5E1), 2);
      canvas.restore();
    }

    // head translate(0,56)
    canvas.save();
    canvas.translate(0, 56);
    canvas.drawLine(
        const Offset(0, -176),
        const Offset(0, -199),
        Paint()
          ..color = const Color(0xFF2C2E33)
          ..strokeWidth = 3
          ..strokeCap = StrokeCap.round);
    canvas.drawCircle(
        const Offset(0, -205),
        13,
        Paint()
          ..shader = dartui.Gradient.radial(const Offset(0, -205), 13,
              const [Color(0x8C44FF9C), Color(0x0044FF9C)]));
    canvas.drawCircle(
        const Offset(0, -205), 5.5, Paint()..color = const Color(0xFF44FF9C));
    canvas.drawCircle(const Offset(-1.6, -206.6), 1.8,
        Paint()..color = const Color(0xB3FFFFFF));
    for (final ex in [-61.0, 61.0]) {
      canvas.drawCircle(Offset(ex, -122), 9.5, bodyPaint);
      canvas.drawCircle(
          Offset(ex, -122),
          9.5,
          Paint()
            ..style = PaintingStyle.stroke
            ..color = const Color(0xFF08080A));
    }
    canvas.drawCircle(
        const Offset(0, -118),
        62,
        Paint()
          ..shader = linear(const Offset(0, -180), const Offset(0, -56),
              const [Color(0xFF3D4046), Color(0xFF232529), Color(0xFF131416)]));
    canvas.drawCircle(
        const Offset(0, -118),
        62,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4
          ..color = const Color(0xFF08080A));
    final outer = RRect.fromRectAndRadius(
        const Rect.fromLTWH(-52, -162, 104, 70), const Radius.circular(33));
    canvas.drawRRect(outer, Paint()..color = const Color(0xFF0A0A0C));
    canvas.drawRRect(
        outer,
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0xFF3A3D43).withValues(alpha: .7));
    final inner = RRect.fromRectAndRadius(
        const Rect.fromLTWH(-49, -159, 98, 64), const Radius.circular(30));
    canvas.drawRRect(
        inner,
        Paint()
          ..shader = linear(const Offset(0, -159), const Offset(0, -95),
              const [Color(0xFF16171C), Color(0xFF030304)]));
    canvas.save();
    canvas.clipRRect(inner);
    // eyes translate(eyesX,-127)
    canvas.save();
    canvas.translate(eyesX, -127);
    for (final ex in [-21.0, 21.0]) {
      canvas.save();
      canvas.translate(ex, 0);
      canvas.drawOval(
          Rect.fromCenter(center: Offset.zero, width: 35, height: 39),
          Paint()
            ..shader = dartui.Gradient.radial(
                const Offset(-1.75, -3.9),
                13.65,
                const [Color(0xFFFDFDF8), Color(0xFFE4E5DE), Color(0xFFA9ABA6)],
                const [0, .5, 1]));
      canvas.drawCircle(
          Offset.zero,
          11,
          Paint()
            ..shader = dartui.Gradient.radial(
                Offset.zero,
                11,
                const [Color(0xFF06431F), Color(0xFF3DF28F), Color(0xFF050505)],
                const [0, .5, 1]));
      canvas.drawCircle(
          Offset.zero, pupilR, Paint()..color = const Color(0xFF060706));
      canvas.drawCircle(const Offset(-3.5, -4.5), 2.6,
          Paint()..color = const Color(0xE6FFFFFF));
      canvas.restore();
    }
    canvas.restore();
    // mouth
    canvas.drawPath(
        _svgPath(mouthD),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round
          ..color = const Color(0xFF44FF9C));
    canvas.restore();
    canvas.restore(); // head

    canvas.restore(); // body
  }

  @override
  bool shouldRepaint(_RoamPainter old) => true;
}

Path _svgPath(String d) {
  final path = Path();
  final tokens = RegExp(r'[MLHVCQZA]|-?\d*\.?\d+')
      .allMatches(d)
      .map((m) => m.group(0)!)
      .toList();
  var i = 0;
  double n() => double.parse(tokens[i++]);
  var cmd = '';
  var cx = 0.0, cy = 0.0;
  while (i < tokens.length) {
    final tk = tokens[i];
    if (RegExp(r'^[MLHVCQZA]$').hasMatch(tk)) {
      cmd = tk;
      i++;
      if (cmd == 'Z') {
        path.close();
        continue;
      }
    }
    switch (cmd) {
      case 'M':
        cx = n();
        cy = n();
        path.moveTo(cx, cy);
        cmd = 'L';
      case 'L':
        cx = n();
        cy = n();
        path.lineTo(cx, cy);
      case 'H':
        cx = n();
        path.lineTo(cx, cy);
      case 'V':
        cy = n();
        path.lineTo(cx, cy);
      case 'Q':
        final x1 = n(), y1 = n();
        cx = n();
        cy = n();
        path.quadraticBezierTo(x1, y1, cx, cy);
      case 'C':
        final x1 = n(), y1 = n(), x2 = n(), y2 = n();
        cx = n();
        cy = n();
        path.cubicTo(x1, y1, x2, y2, cx, cy);
      case 'A':
        n();
        n();
        n();
        n();
        n();
        cx = n();
        cy = n();
        path.lineTo(cx, cy);
      default:
        i++;
    }
  }
  return path;
}

/// Toolbox widget used inside the dial (also used with [ToolboxPainter]).
class DialToolbox extends StatelessWidget {
  final bool open;
  final double lidDeg;
  const DialToolbox({super.key, required this.open, required this.lidDeg});

  @override
  Widget build(BuildContext context) {
    return AnimatedOpacity(
      opacity: open ? 1 : 0,
      duration: const Duration(milliseconds: 160),
      child: AnimatedScale(
        scale: open ? 1.10 : 0.75,
        duration: C.stateChange,
        curve: C.easeStateChange,
        child: Container(
          width: 36,
          height: 32,
          decoration: BoxDecoration(
            color: context.palette.neutralChip,
            borderRadius: BorderRadius.circular(C.rDefault),
            border: Border.all(
                color: context.palette.textPrimary.withValues(alpha: 0.20)),
            boxShadow: const [
              BoxShadow(
                  color: Color(0x66000000), blurRadius: 8, offset: Offset(0, 4))
            ],
          ),
          alignment: Alignment.center,
          child: SizedBox(
              width: 24,
              height: 20,
              child: CustomPaint(painter: ToolboxPainter(lidDeg))),
        ),
      ),
    );
  }
}
