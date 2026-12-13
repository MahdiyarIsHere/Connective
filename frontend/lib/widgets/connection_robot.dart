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
      this.sweat = false});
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
  bool _still = false;
  void press() {
    if (!_still) _pulse = _clock.value;
  }

  void _event() {
    if (widget.events?.value != null) press();
  }

  void _frame(Duration elapsed) {
    final point = widget.pointer?.value;
    final box = context.findRenderObject() as RenderBox?;
    var target = Offset.zero;
    if (point != null && box != null && box.hasSize) {
      final delta = box.globalToLocal(point) - box.size.center(Offset.zero);
      target = delta / math.max(90, delta.distance);
    }
    _look = Offset.lerp(_look, target, .14)!;
    _clock.value = elapsed.inMicroseconds / 1e6;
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
    if (widget.pose != oldWidget.pose) press();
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
                  widget.pose, time, _look, time - _pulse, widget.sweat))));
}

class BlobPainter extends CustomPainter {
  const BlobPainter(this.pose, this.time, this.look, this.elapsed, this.sweat);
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
    final lift = math.sin(time * 2.2);
    final spring = elapsed >= 0 && elapsed < .5
        ? math.sin(elapsed * math.pi * 4) * math.exp(-elapsed * 5)
        : 0.0;
    final scale = size.shortestSide / 160;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.scale(scale);
    final squash = spring * .14 + lift * .023;
    canvas.translate(0, lift * 2 - 2);
    canvas.rotate((busy
            ? math.sin(time * 5) * .32
            : pose == RobotPose.connected
                ? .19
                : -.16) +
        look.dx * .1 +
        spring * .12);
    canvas.scale(1 + squash * .65, 1 - squash);
    final body = Path()
      ..moveTo(-5, -56)
      ..cubicTo(41, -57, 58, -43, 59, -5)
      ..cubicTo(60, 38, 48, 56, 8, 57)
      ..cubicTo(-37, 58, -59, 47, -60, 8)
      ..cubicTo(-61, -34, -49, -55, -5, -56)
      ..close();
    canvas.drawPath(body, Paint()..color = color);
    canvas.translate(look.dx * 10, look.dy * 8);
    final open = ((time % 4.1 - 3.9).abs() * 10).clamp(0.0, 1.0);
    for (final side in [-1.0, 1.0]) {
      final height = busy ? 30 + 10 * math.sin(time * 7 + side) : 9 + 31 * open;
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              Rect.fromCenter(
                  center: Offset(side * 16, -1), width: 17, height: height),
              const Radius.circular(9)),
          Paint()..color = Colors.white);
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
      elapsed != old.elapsed;
}
