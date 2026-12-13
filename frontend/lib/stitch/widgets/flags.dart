import 'package:flutter/material.dart';

import '../../utils/country.dart';
import '../theme.dart';

/// Country flags drawn exactly as the inline SVGs in code1.html
/// (viewBox 24x16). Codes: nl, tr, de, us (flags map in the JS).
/// Any other ISO code uses the app's bundled flag asset (identical
/// box); unknown codes render a neutral placeholder, never a wrong
/// flag.
class FlagView extends StatelessWidget {
  final String code;
  final double width;
  const FlagView({super.key, required this.code, this.width = 20});

  static const _painted = {'nl', 'tr', 'de', 'us'};

  @override
  Widget build(BuildContext context) {
    final h = width * 16 / 24;
    final asset = _painted.contains(code) ? null : flagAssetOf(code);
    if (asset != null) {
      return Container(
        width: width,
        height: h,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(C.rXs),
          border: Border.all(
              color: context.palette.textPrimary.withValues(alpha: 0.15)),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(C.rXs),
          child: Image.asset(asset,
              width: width,
              height: h,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const SizedBox.shrink()),
        ),
      );
    }
    if (code.isEmpty) {
      return Container(
        width: width,
        height: h,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: context.palette.surfacePressed,
          borderRadius: BorderRadius.circular(C.rXs),
          border: Border.all(
              color: context.palette.textPrimary.withValues(alpha: 0.15)),
        ),
        child: Icon(Icons.public,
            size: width * 0.7, color: context.palette.textTertiary),
      );
    }
    return Container(
      width: width,
      height: h,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(C.rXs),
        border: Border.all(
            color: context.palette.textPrimary.withValues(alpha: 0.15)),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(C.rXs),
        child: CustomPaint(painter: _FlagPainter(code)),
      ),
    );
  }
}

class _FlagPainter extends CustomPainter {
  final String code;
  const _FlagPainter(this.code);

  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 24;
    final sy = size.height / 16;
    void rect(double x, double y, double w, double h, Color c) {
      canvas.drawRect(
          Rect.fromLTWH(x * sx, y * sy, w * sx, h * sy), Paint()..color = c);
    }

    void circle(double cx, double cy, double r, Color c) {
      canvas.drawCircle(Offset(cx * sx, cy * sy), r * sx, Paint()..color = c);
    }

    switch (code) {
      case 'tr':
        rect(0, 0, 24, 16, const Color(0xFFE30A17));
        circle(9.5, 8, 4, const Color(0xFFFFFFFF));
        circle(10.7, 8, 3.2, const Color(0xFFE30A17));
        final p = Path()
          ..moveTo(14 * sx, 8 * sy)
          ..lineTo(15.5 * sx, 8.5 * sy)
          ..lineTo(14.6 * sx, 7.2 * sy)
          ..lineTo(14.6 * sx, 8.8 * sy)
          ..lineTo(15.5 * sx, 7.5 * sy)
          ..close();
        canvas.drawPath(p, Paint()..color = const Color(0xFFFFFFFF));
      case 'de':
        rect(0, 0, 24, 5.33, const Color(0xFF111111));
        rect(0, 5.33, 24, 5.33, const Color(0xFFDD0000));
        rect(0, 10.66, 24, 5.34, const Color(0xFFFFCE00));
      case 'us':
        rect(0, 0, 24, 16, const Color(0xFFB22234));
        rect(0, 2.3, 24, 2.3, const Color(0xFFFFFFFF));
        rect(0, 6.9, 24, 2.3, const Color(0xFFFFFFFF));
        rect(0, 11.5, 24, 2.3, const Color(0xFFFFFFFF));
        rect(0, 0, 10, 9, const Color(0xFF3C3B6E));
      case 'nl':
      default:
        rect(0, 0, 24, 5.33, const Color(0xFFAE1C28));
        rect(0, 5.33, 24, 5.33, const Color(0xFFFFFFFF));
        rect(0, 10.66, 24, 5.34, const Color(0xFF21468B));
    }
  }

  @override
  bool shouldRepaint(_FlagPainter old) => old.code != code;
}
