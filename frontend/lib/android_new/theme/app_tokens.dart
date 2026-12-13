import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

/// Design tokens transcribed 1:1 from the Stitch Tailwind config shared by
/// all three screens (Dashboard / Settings / Updates). No values changed.
abstract final class AppColors {
  static const Color primary = Color(0xFF88B6FF);
  static const Color onPrimary = Color(0xFF0B2545);
  static const Color primaryContainer = Color(0xFF215ED6);
  static const Color onPrimaryContainer = Color(0xFFEFF6FF);
  static const Color secondary = Color(0xFF7DD3FC);
  static const Color onSecondary = Color(0xFF082F49);
  static const Color secondaryContainer = Color(0xFF0284C7);
  static const Color onSecondaryContainer = Color(0xFF131415);
  static const Color tertiary = Color(0xFF52C9A4);
  static const Color onTertiary = Color(0xFF022C22);
  static const Color tertiaryContainer = Color(0xFF059669);
  static const Color onTertiaryContainer = Color(0xFF1B1C1C);
  static const Color error = Color(0xFFFCA5A5);
  static const Color onError = Color(0xFF450A0A);
  static const Color errorContainer = Color(0xFF991B1B);
  static const Color onErrorContainer = Color(0xFFFEF2F2);
  static const Color background = Color(0xFF0C111B);
  static const Color onBackground = Color(0xFFEDF3FC);
  static const Color surface = Color(0xFF121A26);
  static const Color surfaceDim = Color(0xFF0C111B);
  static const Color surfaceBright = Color(0xFF34363D);
  static const Color surfaceContainerLowest = Color(0xFF0C111B);
  static const Color surfaceContainerLow = Color(0xFF161E2B);
  static const Color surfaceContainer = Color(0xFF1D2838);
  static const Color surfaceContainerHigh = Color(0xFF253246);
  static const Color surfaceContainerHighest = Color(0xFF32435A);
  static const Color onSurface = Color(0xFFEDF3FC);
  static const Color surfaceVariant = Color(0xFF253246);
  static const Color onSurfaceVariant = Color(0xFFA4B4CA);
  static const Color outline = Color(0xFF899AB2);
  static const Color outlineVariant = Color(0xFF2A3648);
  static const Color inverseSurface = Color(0xFFF1F5F9);
  static const Color inverseOnSurface = Color(0xFF1E293B);
  static const Color inversePrimary = Color(0xFF1D4ED8);
}

/// Border radius tokens: xs 4, sm 6, DEFAULT 8, md 10, lg 12, full 9999.
abstract final class AppRadius {
  static const double xs = 4;
  static const double sm = 6;
  static const double base = 8;
  static const double md = 12;
  static const double lg = 14;
  static const double full = 9999;

  static BorderRadius get xsAll => BorderRadius.circular(xs);
  static BorderRadius get smAll => BorderRadius.circular(sm);
  static BorderRadius get baseAll => BorderRadius.circular(base);
  static BorderRadius get mdAll => BorderRadius.circular(md);
  static BorderRadius get lgAll => BorderRadius.circular(lg);
  static BorderRadius get fullAll => BorderRadius.circular(full);
}

/// Spacing tokens: gutter-xs 4, sm 8, md 12, lg 16, xl 24.
abstract final class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 24;
}

/// Transition tokens from the config.
abstract final class AppMotion {
  static const Duration stateChange = Duration(milliseconds: 120);
  static const Duration tabSlide = Duration(milliseconds: 200);
  static const Duration pulseRing = Duration(milliseconds: 2400);
  static const Curve stateChangeCurve = Cubic(0.2, 0, 0, 1);
  static const Curve tabSlideCurve = Cubic(0.2, 0, 0, 1);
  static const Curve radioPopCurve = Cubic(0.2, 1.25, 0.35, 1);
}

/// Font-size tokens (fontSize / lineHeight / letterSpacing / weight).
abstract final class AppText {
  static TextStyle displayLg(Color color) => GoogleFonts.spaceGrotesk(
        fontSize: 36,
        height: 42 / 36,
        letterSpacing: -0.5,
        fontWeight: FontWeight.w700,
        color: color,
      );

  static TextStyle displayLgMobile(Color color) => GoogleFonts.spaceGrotesk(
        fontSize: 28,
        height: 34 / 28,
        letterSpacing: -0.25,
        fontWeight: FontWeight.w700,
        color: color,
      );

  static TextStyle headlineLg(Color color) => GoogleFonts.spaceGrotesk(
        fontSize: 24,
        height: 30 / 24,
        letterSpacing: -0.25,
        fontWeight: FontWeight.w600,
        color: color,
      );

  static TextStyle headlineMd(Color color) => GoogleFonts.spaceGrotesk(
        fontSize: 18,
        height: 24 / 18,
        letterSpacing: -0.15,
        fontWeight: FontWeight.w600,
        color: color,
      );

  static TextStyle titleMd(Color color) => GoogleFonts.inter(
        fontSize: 15,
        height: 21 / 15,
        fontWeight: FontWeight.w600,
        color: color,
      );

  static TextStyle bodyMd(Color color) => GoogleFonts.inter(
        fontSize: 14,
        height: 20 / 14,
        fontWeight: FontWeight.w400,
        color: color,
      );

  static TextStyle bodySm(Color color) => GoogleFonts.inter(
        fontSize: 13,
        height: 18 / 13,
        fontWeight: FontWeight.w400,
        color: color,
      );

  static TextStyle labelLg(Color color) => GoogleFonts.inter(
        fontSize: 14,
        height: 20 / 14,
        fontWeight: FontWeight.w500,
        color: color,
      );

  static TextStyle labelSm(Color color) => GoogleFonts.inter(
        fontSize: 12,
        height: 16 / 12,
        letterSpacing: 0.2,
        fontWeight: FontWeight.w500,
        color: color,
      );

  static TextStyle monoLg(Color color) => GoogleFonts.jetBrainsMono(
        fontSize: 20,
        height: 26 / 20,
        letterSpacing: -0.25,
        fontWeight: FontWeight.w600,
        color: color,
      );

  static TextStyle monoMd(Color color) => GoogleFonts.jetBrainsMono(
        fontSize: 13,
        height: 18 / 13,
        fontWeight: FontWeight.w500,
        color: color,
      );

  static TextStyle monoSm(Color color) => GoogleFonts.jetBrainsMono(
        fontSize: 12,
        height: 16 / 12,
        letterSpacing: 0.1,
        fontWeight: FontWeight.w500,
        color: color,
      );

  /// `tabular-nums` from the markup.
  static const List<FontFeature> tabularNums = [FontFeature.tabularFigures()];
}

extension AppColorAlpha on Color {
  Color a(double alpha) => withValues(alpha: alpha);
}

/// `border-on-surface/10` etc.
Color onSurfaceBorder(double alpha) =>
    AppColors.onSurface.withValues(alpha: alpha);
