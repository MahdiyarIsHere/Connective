import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../widgets/connection_robot.dart';

const paintings = [
  ('assets/paintings/shower-cat.jpg', 'A cat in a pink shower cap'),
  ('assets/paintings/shades.jpg', 'A dog wearing sunglasses'),
  ('assets/paintings/alpaca.jpg', 'A smiling alpaca'),
];

/// The reveal and the hand sample the same clock, even on a slow frame.
class BrushPass {
  static const count = 10;
  static const duration = 15.0;
  static const _contact = .84;
  final double seconds;
  const BrushPass(this.seconds);

  double get _phase => (seconds / duration).clamp(0.0, 1.0) * count;
  int get row => math.min(count - 1, _phase.floor());
  double get _fraction => _phase - row;
  double get turn => row == count - 1
      ? 0
      : ((_fraction - _contact) / (1 - _contact)).clamp(0.0, 1.0);
  double get sweep => Curves.easeInOutSine.transform(
      (_fraction / (row == count - 1 ? 1 : _contact)).clamp(0.0, 1.0));
  bool get finished => seconds >= duration;
  double get x => row.isEven ? sweep : 1 - sweep;

  // All ten passes share the same waviness, so adjacent rows overlap cleanly.
  static double wave(double x) =>
      .012 * math.sin(x * math.pi * 2) - .018 * (x - .5);

  Offset tip(double side) {
    final next = row == count - 1 ? 0 : Curves.easeInOut.transform(turn);
    return Offset(x, (row + .5 + next) / count + wave(x)) * side;
  }
}

class PaintedPicture extends StatelessWidget {
  final int index;
  final BrushPass pass;
  const PaintedPicture({super.key, required this.index, required this.pass});

  @override
  Widget build(BuildContext context) {
    final picture = paintings[index];
    return IgnorePointer(
      child: Semantics(
        image: true,
        label: pass.finished
            ? picture.$2
            : 'Painting, stroke ${pass.row + 1} of ${BrushPass.count}',
        child: CustomPaint(
          painter: const _Easel(),
          child: ColoredBox(
            color: const Color(0xfffff8e7),
            child: ClipPath(
              clipper: _WetPaint(pass),
              child: Image.asset(picture.$1,
                  fit: BoxFit.cover, excludeFromSemantics: true),
            ),
          ),
        ),
      ),
    );
  }
}

class _WetPaint extends CustomClipper<Path> {
  final BrushPass pass;
  const _WetPaint(this.pass);

  @override
  Path getClip(Size size) {
    if (pass.finished) return Path()..addRect(Offset.zero & size);
    final side = size.width;
    final path = Path();
    // A single winding mask avoids seams between finished passes. Uneven
    // bristles are deterministic so they stay put as the brush travels.
    void band(double left, double right, int rows) {
      if (rows == 0 || left == right) return;
      path.moveTo(right * side, 0);
      for (var j = (right * 128).ceil(); j >= (left * 128).floor(); j--) {
        final x = (j / 128).clamp(left, right);
        final y = rows == BrushPass.count
            ? 1.0
            : rows / BrushPass.count +
                BrushPass.wave(x) +
                .006 * math.sin(j * 37) +
                .004 * math.cos(j * 5);
        path.lineTo(x * side, y * side);
      }
      path.lineTo(left * side, 0);
      path.close();
    }

    band(0, 1, pass.row);
    final tip = pass.tip(side);
    if (pass.sweep > 0) {
      final left = pass.row.isEven ? 0.0 : pass.x;
      final right = pass.row.isEven ? pass.x : 1.0;
      band(left, right, pass.row + 1);
      if (pass.turn == 0) {
        for (var i = -5; i <= 5; i++) {
          final reach = side * (.011 + .006 * math.sin(i * 13));
          path.addRect(Rect.fromCenter(
              center: tip + Offset(0, i * side / 110),
              width: reach * 2,
              height: side / 100));
        }
      }
    }
    return path;
  }

  @override
  bool shouldReclip(_WetPaint old) => pass.seconds != old.pass.seconds;
}

class _Easel extends CustomPainter {
  const _Easel();
  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width;
    final wood = Paint()
      ..color = const Color(0xffa95d34)
      ..strokeWidth = 10
      ..strokeCap = StrokeCap.round;
    for (final sign in [-1, 1]) {
      canvas.drawLine(
          Offset(s * .5, -16), Offset(s * (.5 + sign * .39), s + 35), wood);
    }
    final frame = RRect.fromRectAndRadius(
        (Offset.zero & size).inflate(8), const Radius.circular(4));
    canvas.drawShadow(
        Path()..addRRect(frame), const Color(0x99081324), 10, false);
    canvas.drawRRect(frame, Paint()..color = const Color(0xfffff8e7));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTWH(-17, s + 7, s + 34, 10), const Radius.circular(4)),
        Paint()..color = const Color(0xffdb9357));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTWH(s / 2 - 18, -14, 36, 10), const Radius.circular(3)),
        Paint()..color = const Color(0xffdb9357));
  }

  @override
  bool shouldRepaint(_Easel old) => false;
}

/// The blob moves its feet and leans independently of the brush. The handle
/// always ends at the wet edge, including when it lifts to start a new row.
class ArtistPainter extends CustomPainter {
  const ArtistPainter(this.tip, this.pass, this.time);
  final Offset tip;
  final BrushPass pass;
  final double time;

  @override
  void paint(Canvas canvas, Size size) {
    final step = pass.finished ? 0.0 : math.sin(time * 12);
    final lift = math.sin(math.pi * pass.turn);
    final finished = pass.finished;
    final hop = finished
        ? math.sin(math.pi * ((pass.seconds - 15) / .5).clamp(0, 1)) * 12
        : 0.0;
    final body = Offset(44, 54 - hop);
    final ink = Paint()
      ..color = const Color(0xff162b48)
      ..strokeCap = StrokeCap.round;
    final white = Paint()..color = const Color(0xffedf5ff);
    final target = tip + Offset(2 * lift, -10 * lift);
    final grip = Offset.lerp(body, target, .48)!;
    for (final sign in [-1, 1]) {
      final foot = body +
          Offset(
              10.0 * sign, 23 - (finished ? 0 : math.max(0, sign * step) * 4));
      canvas.drawOval(Rect.fromCenter(center: foot, width: 12, height: 7), ink);
    }
    final palette = body + const Offset(-23, 7);
    ink.strokeWidth = 4;
    canvas.drawLine(body, grip, ink);
    canvas.drawLine(body, palette, ink);
    canvas.save();
    canvas.translate(body.dx - 29, body.dy - 29);
    BlobPainter(RobotPose.connected, time,
            finished ? const Offset(.6, -.2) : const Offset(.9, -.6), 1, false,
            arrival: finished ? pass.seconds - BrushPass.duration : 1)
        .paint(canvas, const Size.square(58));
    canvas.restore();
    // A tilted beret and a little palette make the pose legible at dial size.
    canvas.save();
    canvas.translate(body.dx - 4, body.dy - 21 - hop * .35);
    canvas.rotate(-.22 + step * .04);
    canvas.drawOval(const Rect.fromLTWH(-21, -7, 42, 13), ink);
    canvas.drawCircle(const Offset(-3, -8), 3, ink);
    canvas.restore();
    canvas.drawOval(Rect.fromCenter(center: palette, width: 24, height: 16),
        Paint()..color = const Color(0xfff0bd79));
    const pigments = [
      Color(0xfffb5367),
      Color(0xffffe056),
      Color(0xff3a7aff),
      Color(0xff00c7a3)
    ];
    for (var i = 0; i < pigments.length; i++) {
      canvas.drawCircle(palette + Offset(-7 + i * 4.6, i.isEven ? -2 : 2), 2.2,
          Paint()..color = pigments[i]);
    }
    canvas.save();
    canvas.translate(target.dx, target.dy);
    final shaft = grip - target;
    canvas.rotate(shaft.direction);
    final handle = Offset(shaft.distance + 8, 0);
    canvas.drawLine(Offset.zero, handle, ink..strokeWidth = 6);
    canvas.drawLine(
        Offset.zero,
        handle,
        Paint()
          ..strokeWidth = 4
          ..color = const Color(0xffffb458));
    canvas.drawRect(const Rect.fromLTWH(6, -5, 7, 10),
        Paint()..color = const Color(0xffabc1d8));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(-2, -7, 10, 14), const Radius.circular(2)),
        Paint()..color = pigments[pass.row % pigments.length]);
    canvas.restore();
    canvas.drawCircle(grip, 5.5, ink);
    canvas.drawCircle(grip, 4.5, white);
  }

  @override
  bool shouldRepaint(ArtistPainter old) => old.time != time || old.tip != tip;
}
