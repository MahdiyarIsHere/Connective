import 'dart:math' as math;
import 'package:flutter/material.dart';

void drawStrokePath(Canvas canvas, Path path, Color color, double width) {
  canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = color);
}

/// Toolbox SVG from #dial-toolbox (viewBox 0 0 32 28), lid rotation in degrees.
class ToolboxPainter extends CustomPainter {
  final double lidDeg;
  ToolboxPainter(this.lidDeg);

  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(size.width / 32, size.height / 28);
    canvas.scale(scale);
    final handle = Path()
      ..moveTo(11, 8)
      ..lineTo(11, 5)
      ..arcToPoint(const Offset(13, 3),
          radius: const Radius.circular(2), clockwise: false)
      ..lineTo(19, 3)
      ..arcToPoint(const Offset(21, 5),
          radius: const Radius.circular(2), clockwise: false)
      ..lineTo(21, 8);
    canvas.drawPath(
        handle,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round
          ..color = const Color(0xFF94A3B8));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(3, 8, 26, 16), const Radius.circular(3)),
        Paint()..color = const Color(0xFFB91C1C));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(3, 8, 26, 16), const Radius.circular(3)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = const Color(0xFF0F172A));
    canvas.save();
    canvas.translate(4, 11);
    canvas.rotate(lidDeg * math.pi / 180);
    canvas.translate(-4, -11);
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(2, 8, 28, 6), const Radius.circular(2)),
        Paint()..color = const Color(0xFFEF4444));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(2, 8, 28, 6), const Radius.circular(2)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.4
          ..color = const Color(0xFF0F172A));
    canvas.restore();
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(13, 12, 6, 4), const Radius.circular(1)),
        Paint()..color = const Color(0xFFFBBF24));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(13, 12, 6, 4), const Radius.circular(1)),
        Paint()
          ..style = PaintingStyle.stroke
          ..color = const Color(0xFF0F172A));
  }

  @override
  bool shouldRepaint(ToolboxPainter old) => old.lidDeg != lidDeg;
}
