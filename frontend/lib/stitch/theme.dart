import 'package:flutter/material.dart';

import '../theme/connective_theme.dart';

export '../theme/connective_theme.dart'
    show ConnectiveTheme, ConnectiveThemeTokens;

// Font families: the generated code used google_fonts (runtime network
// fetches — unusable offline on the Windows target and non-deterministic
// in goldens). Families map onto the app's bundled faces with the same
// fallback chain as ConnectiveTheme: Vazirmatn is primary everywhere
// (deterministic on every machine), mono falls back to it when the
// system JetBrains Mono is absent, and emoji markers in server names
// (⭐/♾️) fall back to the bundled/system emoji faces.
const List<String> _stitchTextFallback = <String>[
  'Inter',
  'Noto Color Emoji',
  'Segoe UI Emoji',
  'Noto Sans Symbols 2',
];
const List<String> _stitchMonoFallback = <String>[
  'Vazirmatn',
  'Noto Color Emoji',
  'Segoe UI Emoji',
  'Noto Sans Symbols 2',
];

extension DesktopColors on BuildContext {
  ConnectiveTheme get palette => ConnectiveTheme.of(this);
}

abstract final class C {
  // spacing: gutter-xs/sm/md/lg/xl/section/page-margin
  static const xs = 4.0;
  static const sm = 8.0;
  static const md = 12.0;
  static const lg = 16.0;
  static const xl = 24.0;

  // borderRadius xs/sm/DEFAULT/md/lg/full
  static const rXs = 4.0;
  static const rSm = 6.0;
  static const rDefault = 8.0;
  static const rMd = 10.0;
  static const rLg = 14.0;

  static const stateChange = Duration(milliseconds: 120);
  static const tabSlide = Duration(milliseconds: 200);
  static const liftDuration = Duration(milliseconds: 380);
  static const liftCurve = Cubic(.42, .025, .19, 1.115);
  static const pulseRing = Duration(milliseconds: 2400);

  // transitionTimingFunction state-change: cubic-bezier(0.2, 0, 0, 1)
  static const easeStateChange = Cubic(0.2, 0, 0, 1);
  static const easeTabSlide = Cubic(0.2, 0, 0, 1);
  static const easePulseRing = Curves.easeInOut;
  // bento EASE = cubic-bezier(.2,.8,.2,1)
  static const easeBento = Cubic(0.2, 0.8, 0.2, 1);
}

/// Font families from the HTML <head> links:
/// Inter 400;500;600;700, JetBrains Mono 400;500;600, Space Grotesk 500;600;700.
abstract final class T {
  static TextStyle displayLg({required Color color}) =>
      _sg(22, 28, -0.5, FontWeight.w700, color);
  static TextStyle displayLgMobile({required Color color}) =>
      _sg(20, 26, -0.25, FontWeight.w700, color);
  static TextStyle headlineLg({required Color color}) =>
      _sg(21, 28, -0.45, FontWeight.w700, color);
  static TextStyle headlineMd({required Color color}) =>
      _sg(17, 24, -0.3, FontWeight.w700, color);
  static TextStyle titleMd({required Color color}) =>
      _inter(14, 20, 0, FontWeight.w600, color);
  static TextStyle bodyMd({required Color color}) =>
      _inter(14, 20, 0, FontWeight.w400, color);
  static TextStyle bodySm({required Color color}) =>
      _inter(13, 18, 0, FontWeight.w400, color);
  static TextStyle labelLg({required Color color}) =>
      _inter(13, 18, 0, FontWeight.w600, color);
  static TextStyle labelSm({required Color color}) =>
      _inter(12, 16, 0.2, FontWeight.w500, color);
  static TextStyle monoLg({required Color color}) =>
      _jb(20, 26, -0.25, FontWeight.w600, color);
  static TextStyle monoMd({required Color color}) =>
      _jb(13, 18, 0.1, FontWeight.w500, color);
  static TextStyle monoSm({required Color color}) =>
      _jb(12, 16, 0.1, FontWeight.w500, color);

  static TextStyle _sg(
          double size, double lh, double ls, FontWeight w, Color color) =>
      TextStyle(
          fontSize: size,
          height: lh / size,
          letterSpacing: ls,
          fontWeight: w,
          color: color,
          fontFamily: 'Vazirmatn',
          fontFamilyFallback: _stitchTextFallback);
  static TextStyle _inter(
          double size, double lh, double ls, FontWeight w, Color color) =>
      TextStyle(
          fontSize: size,
          height: lh / size,
          letterSpacing: ls,
          fontWeight: w,
          color: color,
          fontFamily: 'Vazirmatn',
          fontFamilyFallback: _stitchTextFallback);
  static TextStyle _jb(
          double size, double lh, double ls, FontWeight w, Color color) =>
      TextStyle(
          fontSize: size,
          height: lh / size,
          letterSpacing: ls,
          fontWeight: w,
          color: color,
          fontFeatures: const [FontFeature.tabularFigures()],
          fontFamily: 'Vazirmatn',
          fontFamilyFallback: _stitchMonoFallback);
}

/// Quiet solid page background; surfaces and borders carry the hierarchy.
class ConnectiveBackground extends StatelessWidget {
  final Widget child;
  const ConnectiveBackground({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return ColoredBox(color: context.palette.bg, child: child);
  }
}
