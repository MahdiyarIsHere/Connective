import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

enum RobotPose { disconnected, connecting, connected }

/// Shared artwork. Only the isolated canvas repaints while the robot is idle.
class ConnectionRobot extends StatefulWidget {
  const ConnectionRobot(
      {super.key,
      required this.pose,
      this.pointer,
      this.events,
      this.hovered = false,
      this.pressed = false,
      this.sweat = false});
  final bool hovered, pressed;
  final RobotPose pose;
  final ValueListenable<Offset?>? pointer;
  final ValueListenable<String?>? events;
  final bool sweat;
  @override
  State<ConnectionRobot> createState() => ConnectionRobotState();
}

class ConnectionRobotState extends State<ConnectionRobot>
    with SingleTickerProviderStateMixin {
  final _clock = ValueNotifier<double>(0);
  late final Ticker _ticker = createTicker(_frame);
  Offset _look = Offset.zero;
  double _pulse = -1;
  double _arrival = -1, _interest = 0, _pressure = 0;
  double _lastMove = -10;
  Offset? _previous;
  bool _still = false;
  void press() {
    if (!_still) _pulse = _clock.value;
  }

  void _event() {
    if (widget.events?.value != null) press();
  }

  void _frame(Duration elapsed) {
    final time = elapsed.inMicroseconds / 1e6;
    final dt = (time - _clock.value).clamp(0.0, .08);
    // Approach each target independently so the eyes lead the body on a turn.
    double follow(double speed) => 1 - math.exp(-dt * speed);
    _interest += ((widget.hovered ? 1 : 0) - _interest) * follow(10);
    _pressure += ((widget.pressed ? 1 : 0) - _pressure) * follow(26);
    final point = widget.pointer?.value;
    if (point != _previous) {
      _previous = point;
      _lastMove = time;
    }
    final attentive =
        point != null && (widget.hovered || time - _lastMove < 1.8);
    final box = attentive ? context.findRenderObject() as RenderBox? : null;
    final cycle = time % 13;
    var target = Offset(
        cycle > 5 && cycle < 5.85
            ? .54
            : cycle > 10 && cycle < 10.6
                ? -.42
                : 0,
        0);
    if (point != null && box != null && box.hasSize) {
      final delta = box.globalToLocal(point) - box.size.center(Offset.zero);
      target = delta / math.max(56, delta.distance);
    }
    _look = Offset.lerp(_look, target, follow(16))!;
    _clock.value = time;
  }

  @override
  void initState() {
    super.initState();
    widget.events?.addListener(_event);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.disableAnimationsOf(context);
    if (_still) {
      _ticker.stop();
      _look = Offset.zero;
      _pulse = -1;
      _arrival = -1;
      _interest = _pressure = 0;
      _previous = null;
      _clock.value = 0;
    } else if (!_ticker.isActive) {
      _ticker.start();
    }
  }

  @override
  void didUpdateWidget(ConnectionRobot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.events != oldWidget.events) {
      oldWidget.events?.removeListener(_event);
      widget.events?.addListener(_event);
    }
    if (!_still && widget.pose != oldWidget.pose) {
      _arrival = _clock.value;
      press();
    } else if (oldWidget.pressed && !widget.pressed) {
      press();
    }
  }

  @override
  void dispose() {
    widget.events?.removeListener(_event);
    _ticker.dispose();
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
      child: ValueListenableBuilder<double>(
          valueListenable: _clock,
          builder: (context, time, _) => CustomPaint(
              size: const Size.square(148),
              painter: BlobPainter(
                  widget.pose, time, _look, time - _pulse, widget.sweat,
                  interest: _interest,
                  pressure: _pressure,
                  arrival: time - _arrival))));
}

class BlobPainter extends CustomPainter {
  const BlobPainter(this.pose, this.time, this.look, this.elapsed, this.sweat,
      {this.interest = 0, this.pressure = 0, this.arrival = 1});
  final double interest, pressure, arrival;
  final RobotPose pose;
  final double time, elapsed;
  final Offset look;
  final bool sweat;

  // One 4x coverage mask for every pose, size and instance. Filtering the
  // same edge through subpixel transforms avoids re-tessellating a moving
  // curve each frame. Transparent padding keeps the outline clear of clamps.
  static final ui.Image _body = _makeBody();
  static ui.Image _makeBody() {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)
      ..scale(4)
      ..translate(64, 64);
    final shape = Path()
      ..moveTo(-5, -56)
      ..cubicTo(41, -57, 58, -43, 59, -5)
      ..cubicTo(60, 38, 48, 56, 8, 57)
      ..cubicTo(-37, 58, -59, 47, -60, 8)
      ..cubicTo(-61, -34, -49, -55, -5, -56)
      ..close();
    canvas.drawPath(shape, Paint()..color = Colors.white);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(512, 512);
    picture.dispose();
    return image;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final color = switch (pose) {
      RobotPose.disconnected => const Color(0xff148bff),
      RobotPose.connecting => const Color(0xff945aff),
      RobotPose.connected => const Color(0xff00b8a6),
    };
    final busy = pose == RobotPose.connecting;
    final online = pose == RobotPose.connected;
    // A short leap on success followed by a soft landing. No replay on rebuild.
    final jump =
        online && arrival < .42 ? math.sin(math.pi * arrival / .42) : 0.0;
    final landing = online && arrival > .42 && arrival < .62
        ? math.sin(math.pi * (arrival - .42) / .2)
        : 0.0;
    final lift = math.sin(time * (online ? 1.7 : 2.2));
    final search = busy ? math.sin(time * 4) : 0.0;
    final spring = elapsed >= 0 && elapsed < .5
        ? math.sin(elapsed * math.pi * 4) * math.exp(-elapsed * 5)
        : 0.0;
    final scale = size.shortestSide / 160;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(scale);
    final squash = spring * .09 +
        lift * .014 +
        pressure * .13 +
        landing * .09 -
        jump * .06;
    canvas.translate(look.dx * 2 + search * 4,
        lift * 1.6 - 2 + pressure * 6 - interest * 3 - jump * 12 + landing * 4);
    canvas.rotate((busy
            ? search * .17
            : online
                ? .19
                : -.16) +
        look.dx * .065 +
        interest * .08 +
        jump * .14 +
        spring * .09);
    canvas.scale(1 + squash * .65, 1 - squash);
    canvas.drawImageRect(
        _body,
        const Rect.fromLTWH(0, 0, 512, 512),
        const Rect.fromLTWH(-64, -64, 128, 128),
        Paint()
          ..filterQuality = FilterQuality.medium
          ..colorFilter = ColorFilter.mode(color, BlendMode.srcIn));
    canvas.translate(look.dx * 10 + search * 7, look.dy * 8 - jump * 4);
    final cycle = time % 12;
    final nearest = math.min((cycle - 3.8).abs(),
        math.min((cycle - 8.6).abs(), (cycle - 8.88).abs()));
    final open = (nearest * 11).clamp(0.0, 1.0) * (1 - pressure * .67);
    for (final side in [-1.0, 1.0]) {
      final height = busy
          ? 30 + 5 * math.sin(time * 4 + side)
          : 8 + (32 + interest * 4) * open;
      final x = side * 16;
      // Compress the eye before bending it into a smile at the top of the hop.
      final smile = ((jump - .25) / .75).clamp(0.0, 1.0);
      final width = 17 - 7 * jump;
      final eyeHeight = height * (1 - jump);
      if (smile > 0) {
        canvas.drawPath(
            Path()
              ..moveTo(x - 8 * smile, -1 + 3 * smile)
              ..quadraticBezierTo(
                  x, -1 - 19 * smile, x + 8 * smile, -1 + 3 * smile),
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = width
              ..strokeCap = StrokeCap.round
              ..color = Colors.white);
      }
      if (smile < .5) {
        canvas.drawRRect(
            RRect.fromRectAndRadius(
                Rect.fromCenter(
                    center: Offset(x, -1), width: width, height: eyeHeight),
                const Radius.circular(9)),
            Paint()..color = Colors.white);
      }
    }
    if (sweat) {
      canvas.drawCircle(
          const Offset(41, -42), 6, Paint()..color = Colors.white);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(BlobPainter old) =>
      pose != old.pose ||
      time != old.time ||
      sweat != old.sweat ||
      look != old.look ||
      interest != old.interest ||
      pressure != old.pressure ||
      arrival != old.arrival ||
      elapsed != old.elapsed;
}
