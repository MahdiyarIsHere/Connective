import 'dart:async';
import 'dart:math' as math;

import '../../widgets/connection_robot.dart';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme.dart';
import 'painting.dart';
import 'robot.dart' show ToolboxPainter, drawStrokePath;

const _wanderLines = [
  '🚶 just exploring...',
  '👀 nice latency!',
  '🎵 doodoodoo~',
  '👋 hi there!'
];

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
  double _wpX = 0, _wpY = 0;
  static const _setup = .65;
  static const _showUntil = _setup + BrushPass.duration + 3;
  int _picture = -1;
  Rect _paper = Rect.zero;
  BrushPass _pass = const BrushPass(0);
  Offset _tip = Offset.zero;
  bool _reduced = false;
  bool _onStage = true;
  bool _showPicture = false;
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

  double _bucketOpacity = 0;
  double _bucketAngle = 20;
  Offset _bucketPos = const Offset(56, -34);

  String _armLd = 'M-42 -58 Q-68 -36 -58 -14';
  String _armRd = 'M42 -58 Q68 -36 58 -14';
  Offset _handL = const Offset(-58, -14);
  Offset _handR = const Offset(58, -14);
  double _legLcy = -4, _legRcy = -4;
  double _bodyBob = 0, _bodyTilt = 0, _bodyShake = 0, _bodyY = 300;
  bool _bodyScaleSweat = false;
  double _eyesX = 0;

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
    final ids = widget.panelKeys.keys.toList()..shuffle(_rng);
    Rect? picked;
    for (final id in ids) {
      picked = _panelRect(id);
      if (picked != null) break;
    }
    final box = picked ?? const Rect.fromLTWH(100, 100, 460, 320);
    final minX = math.max(80.0, box.left + 80);
    final maxX = math.min(_size.width - 120, box.left + box.width - 96);
    final minY = math.max(80.0, box.top + 28);
    final maxY = math.min(_size.height - 120, box.top + box.height - 96);
    _wpX = minX + _rng.nextDouble() * math.max(40.0, maxX - minX);
    _wpY = minY + _rng.nextDouble() * math.max(40.0, maxY - minY);
  }

  void _paintFrame() {
    final side =
        math.min(236.0, math.min(_size.width * .45, _size.height * .43));
    // Stage the picture beside the power button, leaving it available.
    final center = _dialCenter() + const Offset(48, 48);
    final right = center.dx + 216;
    final x =
        (right + side + 36 <= _size.width ? right : center.dx - 136 - side)
            .clamp(128.0, math.max(128.0, _size.width - side - 36))
            .toDouble();
    final y = (center.dy - side / 2)
        .clamp(70.0, math.max(70.0, _size.height - side - 96))
        .toDouble();
    _paper = Rect.fromLTWH(x, y, side, side);
    _pass = BrushPass(math.max(0.0, _animT - _setup));
    final enter = Curves.easeInOut.transform((_animT / _setup).clamp(0.0, 1.0));
    final stepAside = Curves.easeOutCubic.transform(
        ((_pass.seconds - BrushPass.duration) / .48).clamp(0.0, 1.0));
    final edge = _paper.topLeft + _pass.tip(side);
    final goal = edge + Offset(-86 - 42 * stepAside, -15 + 9 * stepAside);
    final pos = Offset.lerp(Offset(_homeX, _homeY), goal, enter)!;
    _rx = pos.dx;
    _ry = pos.dy - math.sin(enter * math.pi) * 58;
    _tip = Offset.lerp(const Offset(78, 23), edge - Offset(_rx, _ry), enter)! +
        const Offset(-42, -13) * stepAside;
    if (_animT > _showUntil) {
      _paintOpacity = (1 - (_animT - _showUntil) / .34).clamp(0.0, 1.0);
      if (_paintOpacity == 0) {
        _showPicture = false;
        _startFlee();
      }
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
        i.isEven ? const Color(0xff7dd3fc) : const Color(0xff38bdf8),
        _animT,
      ));
    }
    _splashAt = _animT;
    _beat(0.420, () {
      _showPicture = false;
      _paintOpacity = 1;
      _drops.clear();
      _splashAt = -1;
    });
  }

  void triggerEscape([String? forced]) {
    if (_mode != _Mode.idle ||
        !_onStage ||
        _reduced ||
        widget.dialKey.currentContext == null) {
      return;
    }
    _paint = forced != null ? forced == 'paint' : _rng.nextDouble() < 0.55;
    final c = _dialCenter();
    _homeX = c.dx;
    _homeY = c.dy;
    _rx = c.dx;
    _ry = c.dy;
    _mode = _Mode.roam;
    _animT = 0;
    _paintOpacity = 1;
    _showPicture = _paint;
    if (_paint) {
      _picture = (_picture + 1) % paintings.length;
      _paintFrame();
    } else {
      _pickWaypoint();
    }
    _syncTicker();
    widget.onDialReaction(null, false);
    _lineIdx = 0;
    _beats.clear();

    widget.onDialHidden(true);
    _bucketOpacity = 0;
    _bubble = '🦾 arms & legs!';
    _bubbleVisible = !_paint;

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
      if (!_paint && _mode == _Mode.roam) {
        _bubble = _wanderLines[0];
      }
    });
    if (mounted) setState(() {});
  }

  void _catchRobot() {
    if (_mode != _Mode.roam) return;
    _mode = _Mode.scared;
    _bubbleVisible = true;
    _bubble = '😱 EEK!';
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
      final dt = (elapsed - _last).inMicroseconds / 1e6;
      _last = elapsed;
      _tick(_mode == _Mode.roam && _paint ? dt : math.min(dt, .05));
      _syncTicker();
      setState(() {});
    });
    _autoTimer = Timer.periodic(const Duration(minutes: 30), (_) {
      if (_appVisible) triggerEscape();
    });
  }

  void _syncTicker() {
    final active = _appVisible &&
        _onStage &&
        !_reduced &&
        (_mode != _Mode.idle || _beats.isNotEmpty || _drops.isNotEmpty);
    if (active && !_ticker.isActive) {
      _last = Duration.zero;
      _ticker.start();
    } else if (!active && _ticker.isActive) {
      _ticker.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _onStage = TickerMode.valuesOf(context).enabled;
    _reduced = MediaQuery.disableAnimationsOf(context);
    if (_reduced && (_mode != _Mode.idle || _beats.isNotEmpty)) {
      _mode = _Mode.idle;
      _showPicture = false;
      _drops.clear();
      _beats.clear();
      _splashAt = _toolboxHide1At = _toolboxHide2At = -1;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.onDialHidden(false);
        widget.onToolbox(false, 0);
        widget.onDialReaction(null, false);
      });
    }
    _syncTicker();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appVisible = state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    _syncTicker();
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
        if (_paint) {
          _paintFrame();
          return;
        }
        final dx = _wpX - _rx;
        final dy = _wpY - _ry;
        final dist = math.sqrt(dx * dx + dy * dy);
        if (dist < 10) {
          _pickWaypoint();
          const lines = _wanderLines;
          _lineIdx = (_lineIdx + 1) % lines.length;
          _bubble = lines[_lineIdx];
        } else {
          const speed = 92.0;
          _rx += (dx / dist) * speed * dt;
          _ry += (dy / dist) * speed * dt;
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
        if (_mode == _Mode.idle) {
          return const SizedBox.shrink();
        }
        return Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.none,
          children: [
            if (_showPicture)
              Positioned.fromRect(
                rect: _paper,
                child: Opacity(
                  opacity: _paintOpacity,
                  child: Transform.scale(
                    scale: Curves.easeOutBack
                        .transform((_animT / .45).clamp(0.0, 1.0)),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _catchRobot,
                      child: RepaintBoundary(
                          child: PaintedPicture(index: _picture, pass: _pass)),
                    ),
                  ),
                ),
              ),
            if (_drops.isNotEmpty)
              IgnorePointer(
                  child: CustomPaint(painter: _SplashPainter(_drops, _animT))),
            Positioned(
              left: _rx,
              top: _ry,
              width: 96,
              height: 96,
              child: GestureDetector(
                key: const Key('roaming-blob'),
                behavior: HitTestBehavior.opaque,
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
                      if (_mode == _Mode.roam && _paint)
                        CustomPaint(
                            size: const Size.square(96),
                            painter: ArtistPainter(_tip, _pass, _animT))
                      else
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
                            bucketOpacity: _bucketOpacity,
                            bucketPos: _bucketPos,
                            bucketAngle: _bucketAngle,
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

class _SplashPainter extends CustomPainter {
  final List<_Drop> drops;
  final double animT;
  _SplashPainter(this.drops, this.animT);

  @override
  void paint(Canvas canvas, Size size) {
    for (final d in drops) {
      final u = ((animT - d.t0) / 0.42).clamp(0.0, 1.0);
      final ease = 1 - math.pow(1 - u, 3);
      final pos = Offset.lerp(d.from, d.to, ease.toDouble())!;
      canvas.drawCircle(
          pos, d.r, Paint()..color = d.color.withValues(alpha: 0.85 * (1 - u)));
    }
  }

  @override
  bool shouldRepaint(_SplashPainter old) => true;
}

class _RoamPainter extends CustomPainter {
  final double bobY, tilt, shake;
  final bool sweatScale;
  final double limbScale, limbOpacity, limbDx, limbDy;
  final double legLcy, legRcy;
  final String armLd, armRd;
  final Offset handL, handR;
  final double bucketOpacity, bucketAngle;
  final Offset bucketPos;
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
    required this.bucketOpacity,
    required this.bucketAngle,
    required this.bucketPos,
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

    final bodyPaint = Paint()..color = const Color(0xffdfedff);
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
          ..color = const Color(0xFFFFFFFF)
              .withValues(alpha: limbOpacity.clamp(0, 1)));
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

    // bucket
    if (bucketOpacity > 0) {
      canvas.saveLayer(
          null,
          Paint()
            ..color = const Color(0xFFFFFFFF).withValues(alpha: bucketOpacity));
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

    canvas.translate(-85, -126);
    BlobPainter(sweatScale ? RobotPose.disconnected : RobotPose.connected, 0,
            Offset(eyesX / 4, 0), 1, sweatScale)
        .paint(canvas, const Size.square(170));
    canvas.restore();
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
