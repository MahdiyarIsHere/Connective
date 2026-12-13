import 'dart:math' as math;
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
    // A glance to either side, with a long rest between glances.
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
  @override
  void paint(Canvas canvas, Size size) {
    final color = switch (pose) {
      RobotPose.disconnected => const Color(0xff148bff),
      RobotPose.connecting => const Color(0xff945aff),
      RobotPose.connected => const Color(0xff00b8a6),
    };
    final busy = pose == RobotPose.connecting;
    final online = pose == RobotPose.connected;
    final lift = math.sin(time * (online ? 1.7 : 2.2));
    // A short leap on success followed by a soft landing. No replay on rebuild.
    final jump =
        online && arrival < .42 ? math.sin(math.pi * arrival / .42) : 0.0;
    final landing = online && arrival > .42 && arrival < .62
        ? math.sin(math.pi * (arrival - .42) / .2)
        : 0.0;
    final search = busy ? math.sin(time * 5) : 0.0;
    final spring = elapsed >= 0 && elapsed < .5
        ? math.sin(elapsed * math.pi * 4) * math.exp(-elapsed * 5)
        : 0.0;
    final scale = size.shortestSide / 160;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(scale);
    final squash =
        spring * .13 + lift * .023 + pressure * .17 + landing * .1 - jump * .07;
    canvas.translate(look.dx * 3 + search * 5,
        lift * 2 - 2 + pressure * 8 - interest * 4 - jump * 12 + landing * 4);
    canvas.rotate((busy
            ? search * .24
            : pose == RobotPose.connected
                ? .19
                : -.16) +
        look.dx * .1 +
        interest * .11 +
        jump * .14 +
        spring * .12);
    canvas.scale(1 + squash * .65, 1 - squash);
    final sway = look.dx * 4 + search * 6 + spring * 7;
    final body = Path()
      ..moveTo(-5, -56)
      ..cubicTo(41 + sway, -57, 58 + sway, -43, 59, -5)
      ..cubicTo(60, 38, 48, 56, 8, 57)
      ..cubicTo(-37, 58, -59, 47, -60, 8)
      ..cubicTo(-61 + sway, -34, -49 + sway, -55, -5, -56)
      ..close();
    canvas.drawPath(body, Paint()..color = color);
    canvas.translate(look.dx * 10 + search * 7, look.dy * 8 - jump * 4);
    final cycle = time % 12;
    final nearest = math.min((cycle - 3.8).abs(),
        math.min((cycle - 8.6).abs(), (cycle - 8.88).abs()));
    final open = (nearest * 11).clamp(0.0, 1.0) * (1 - pressure * .67);
    for (final side in [-1.0, 1.0]) {
      final height = busy
          ? 30 + 10 * math.sin(time * 7 + side)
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
