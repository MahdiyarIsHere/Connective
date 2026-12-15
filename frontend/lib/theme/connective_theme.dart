import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'app_accent.dart';

/// Connective design tokens and theme wiring.
///
/// The visual language is a calm, compact, native-feeling desktop utility:
/// neutral surfaces, soft corners, a single blue accent for selection and
/// primary actions, and semantic status colours. Everything here is derived
/// from the design spec's token tables.
///
/// `ConnectiveTheme` is a [ThemeExtension] so screens can read tokens with
/// `ConnectiveTheme.of(context)` and stay theme-aware (light/dark).
class ConnectiveTheme extends ThemeExtension<ConnectiveTheme> {
  // ---------------------------------------------------------------------------
  // Design tokens (spec section 1)
  //
  // The public token getters live in the `ConnectiveThemeTokens` extension at
  // the bottom of this file. They are declared as private fields here because
  // Dart forbids a static member and an instance member sharing a name, and
  // the legacy compatibility statics below must keep their historical names
  // (surface, border, textPrimary, accent, ...). The extension keeps the
  // instance API (`theme.surface`) identical to a regular final field.
  // ---------------------------------------------------------------------------

  final Color _bg;
  final Color _sidebar;
  final Color _surface;
  final Color _surfaceHover;
  final Color _surfacePressed;
  final Color _surfaceSelected;
  final Color _border;
  final Color _divider;
  final Color _textPrimary;
  final Color _textSecondary;
  final Color _textTertiary;
  final Color _accent;
  final Color _accentHover;
  final Color _accentPressed;
  final Color _accentTint;
  final Color _accentBorder;
  final Color _onAccent;
  final Color _success;
  final Color _successTint;
  final Color _warning;
  final Color _warningTint;
  final Color _warningBorder;
  final Color _danger;
  final Color _dangerTint;
  final Color _neutralChip;
  final Color _favorite;
  final Color _chartDown;
  final Color _chartUp;
  final Color _scrim;
  final Color _switchOff;
  final Color _switchKnob;

  const ConnectiveTheme._({
    required Color bg,
    required Color sidebar,
    required Color surface,
    required Color surfaceHover,
    required Color surfacePressed,
    required Color surfaceSelected,
    required Color border,
    required Color divider,
    required Color textPrimary,
    required Color textSecondary,
    required Color textTertiary,
    required Color accent,
    required Color accentHover,
    required Color accentPressed,
    required Color accentTint,
    required Color accentBorder,
    required Color onAccent,
    required Color success,
    required Color successTint,
    required Color warning,
    required Color warningTint,
    required Color warningBorder,
    required Color danger,
    required Color dangerTint,
    required Color neutralChip,
    required Color favorite,
    required Color chartDown,
    required Color chartUp,
    required Color scrim,
    required Color switchOff,
    required Color switchKnob,
  })  : _bg = bg,
        _sidebar = sidebar,
        _surface = surface,
        _surfaceHover = surfaceHover,
        _surfacePressed = surfacePressed,
        _surfaceSelected = surfaceSelected,
        _border = border,
        _divider = divider,
        _textPrimary = textPrimary,
        _textSecondary = textSecondary,
        _textTertiary = textTertiary,
        _accent = accent,
        _accentHover = accentHover,
        _accentPressed = accentPressed,
        _accentTint = accentTint,
        _accentBorder = accentBorder,
        _onAccent = onAccent,
        _success = success,
        _successTint = successTint,
        _warning = warning,
        _warningTint = warningTint,
        _warningBorder = warningBorder,
        _danger = danger,
        _dangerTint = dangerTint,
        _neutralChip = neutralChip,
        _favorite = favorite,
        _chartDown = chartDown,
        _chartUp = chartUp,
        _scrim = scrim,
        _switchOff = switchOff,
        _switchKnob = switchKnob;

  /// Soft light theme — Direction-B canvas.
  factory ConnectiveTheme.light() {
    return ConnectiveTheme._make(
      bg: const Color(0xFFEFF2F6),
      surface: const Color(0xFFFFFFFF),
      border: const Color(0xFFDDE3EB),
      textPrimary: const Color(0xFF162234),
      textSecondary: const Color(0xFF526278),
      textTertiary: const Color(0xFF69798E),
      accent: const Color(0xFF215ED6),
      accentHover: const Color(0xFF2A63D4),
      accentPressed: const Color(0xFF2458BC),
      success: const Color(0xFF087957),
      warning: const Color(0xFFC98A0B),
      danger: const Color(0xFFD64545),
      chartUp: const Color(0xFF597790),
      favorite: const Color(0xFFE0A526),
      scrimAlpha: 0.40,
    );
  }

  /// Dark theme — Stitch redesign tokens (zinc-tinted graphite,
  /// light-blue primary with dark on-primary, emerald tertiary).
  factory ConnectiveTheme.dark() {
    return ConnectiveTheme._make(
      bg: const Color(0xFF0C111B),
      surface: const Color(0xFF161E2B),
      border: const Color(0xFF2A3648),
      textPrimary: const Color(0xFFEDF3FC),
      textSecondary: const Color(0xFFA4B4CA),
      textTertiary: const Color(0xFF899AB2),
      accent: const Color(0xFF88B6FF),
      accentHover: const Color(0xFFBFDBFE),
      accentPressed: const Color(0xFF60A5FA),
      success: const Color(0xFF52C9A4),
      warning: const Color(0xFFFBBF24),
      danger: const Color(0xFFF87171),
      chartUp: const Color(0xFF9EADC5),
      favorite: _lift(const Color(0xFFE0A526), 0.10),
      scrimAlpha: 0.55,
      onAccent: const Color(0xFF0B2545),
    );
  }

  /// Builds a palette from base colours only. Every tint, hover/pressed
  /// surface and muted chip is *derived* from those bases (accent at ~8%
  /// over surface for accentTint, status at ~10% for status tints, accent
  /// at ~40% for accentBorder), so light and dark are the same token
  /// class with the same derivation rules, not two hand-tuned copies.
  static ConnectiveTheme _make({
    required Color bg,
    required Color surface,
    required Color border,
    required Color textPrimary,
    required Color textSecondary,
    required Color textTertiary,
    required Color accent,
    required Color accentHover,
    required Color accentPressed,
    required Color success,
    required Color warning,
    required Color danger,
    required Color chartUp,
    required Color favorite,
    required double scrimAlpha,
    Color? onAccent,
  }) {
    Color blend(Color fg, double alpha) =>
        Color.alphaBlend(fg.withValues(alpha: alpha), surface);
    return ConnectiveTheme._(
      bg: bg,
      sidebar: Color.alphaBlend(textPrimary.withValues(alpha: 0.045), bg),
      surface: surface,
      surfaceHover: blend(textPrimary, 0.04),
      surfacePressed: blend(textPrimary, 0.08),
      surfaceSelected: blend(textPrimary, 0.06),
      border: border,
      divider: border,
      textPrimary: textPrimary,
      textSecondary: textSecondary,
      textTertiary: textTertiary,
      accent: accent,
      accentHover: accentHover,
      accentPressed: accentPressed,
      accentTint: blend(accent, 0.10),
      accentBorder: blend(accent, 0.32),
      onAccent: onAccent ?? const Color(0xFFFFFFFF),
      success: success,
      successTint: blend(success, 0.10),
      warning: warning,
      warningTint: blend(warning, 0.10),
      warningBorder: blend(warning, 0.32),
      danger: danger,
      dangerTint: blend(danger, 0.10),
      neutralChip: blend(textPrimary, 0.07),
      favorite: favorite,
      chartDown: accent,
      chartUp: chartUp,
      scrim: Color.fromRGBO(0, 0, 0, scrimAlpha),
      switchOff: blend(textPrimary, 0.20),
      switchKnob: surface,
    );
  }

  /// Lightens a colour by [amount] of HSL lightness (dark status lifting).
  static Color _lift(Color c, double amount) {
    final hsl = HSLColor.fromColor(c);
    return hsl
        .withLightness((hsl.lightness + amount).clamp(0.0, 1.0))
        .toColor();
  }

  // ---------------------------------------------------------------------------
  // Radii (spec section 1)
  // ---------------------------------------------------------------------------

  static const double rXxs = 3;
  static const double rCheck = 5;
  static const double rXs = 6;
  static const double rSm = 8;
  static const double rFocus = 9;
  static const double rMd = 10;
  static const double rLg = 12;
  static const double rXl = 16;
  static const double rPill = 999;

  // Direction-B semantic radius aliases (spec: card 14, dialog 16, button 10).
  static const double radiusCard = rLg;
  static const double radiusDialog = rXl;
  static const double radiusButton = rMd;
  static const double radiusPill = rPill;

  /// Fully transparent, so no widget file needs a raw colour literal.
  static const Color transparent = Color(0x00000000);

  /// Neutral shade for hairlines drawn over photographic content (flags),
  /// where a palette colour would not stay neutral in both themes.
  static const Color photoBorder = Color(0xFF000000);

  /// Focus ring geometry (spec section 1): 2px accent at 45% alpha, offset 2.
  static const double focusRingWidth = 2;
  static const double focusRingOffset = 2;

  // ---------------------------------------------------------------------------
  // Spacing scale: 4px base (spec section 1)
  // ---------------------------------------------------------------------------

  static const double s0 = 0;
  static const double s1 = 1;
  static const double s2 = 2;
  static const double s3 = 3;
  static const double s4 = 4;
  static const double s5 = 5;
  static const double s6 = 6;
  static const double s7 = 7;
  static const double s8 = 8;
  static const double s9 = 9;
  static const double s10 = 10;
  static const double s11 = 11;
  static const double s12 = 12;
  static const double s13 = 13;
  static const double s14 = 14;
  static const double s15 = 15;
  static const double s16 = 16;
  static const double s18 = 18;
  static const double s20 = 20;
  static const double s24 = 24;
  static const double s28 = 28;
  static const double s32 = 32;
  static const double s36 = 36;

  // Direction-B layout metrics (spec: page pad 16, card gap 12, card pad 16,
  // row pad 12v/16h, controls 40 tall, list rows 56 min, icons 20, nav 56).
  static const double pagePadding = s16;
  static const double cardGap = s12;
  static const double cardPadding = s16;
  static const double rowPadV = s12;
  static const double rowPadH = s16;
  static const double controlHeight = 40;
  static const double listRowHeight = 56;
  static const double iconSize = 20;
  static const double borderWidth = 1;
  static const double strokeHairline = 1.5;
  static const double strokeThick = 2;
  static const double minTouchTarget = 44;

  // Connection orb geometry (Home hero control).
  static const double orbOuter = 64;
  static const double orbInner = 56;
  static const double orbIconSize = 24;
  static const double orbRingAlphaBusy = 0.35;
  static const double orbRingAlphaIdle = 0.25;
  static const double orbFillAlphaActive = 0.12;
  static const double orbFillAlphaIdle = 0.06;
  static const double chartTooltipMaxWidth = 220;
  static const double compactRowWidth = 480;
  static const double navBarHeight = 56;
  static const double navLabelSize = fs12;
  static const double navIconSize = fs20;
  static const double dotSize = 6;

  // Direction-B component metrics that pages must not hard-code.
  static const double subsEmptyWell = 48;
  static const double subsEmptyTop = 64;
  static const double emptyPanelMinHeight = 96;
  static const double mtuFieldWidth = 96;
  static const double logTimeWidth = 64;
  static const double tagPadV = s4;
  static const double tagPadH = s8;
  static const double latencyWidth = 64;
  static const double numericFieldWidth = 96;
  static const double statusDotSize = 8;
  static const double logLevelWidth = 52;
  static const double logRowPadV = 6;
  static const double radioSize = 18;
  static const double radioDot = 8;
  static const double detailLabelWidth = 96;
  static const double dialogWidth = 410;
  static const double dialogMaxWidth = 440;
  static const double subscriptionHeaderMinHeight = 64;
  static const int maxServerNameLines = 2;

  // ---------------------------------------------------------------------------
  // Type scale (logical pixels). Widgets must not hard-code font sizes; use
  // these constants, or a semantic text style from the getters below.
  // ---------------------------------------------------------------------------

  static const double fs0 = 0;
  static const double fs10 = 10;
  static const double fs10_5 = 10.5;
  static const double fs11 = 11;
  static const double fs11_5 = 11.5;
  static const double fs12 = 12;
  static const double fs12_5 = 12.5;
  static const double fs13 = 13;
  static const double fs13_5 = 13.5;
  static const double fs14 = 14;
  static const double fs15 = 15;
  static const double fs16 = 16;
  static const double fs18 = 18;
  static const double fs20 = 20;
  static const double fs22 = 22;

  /// Tight multi-line leading for dense diagnostic text.
  static const double lineHeightTight = 1.35;
  static const double lineHeightRelaxed = 1.5;

  // ---------------------------------------------------------------------------
  // Layout metrics shared by the shell and pages (spec sections 0 and 2).
  // ---------------------------------------------------------------------------

  static const double sidebarWidth = 224;
  static const double contentMaxWidth = 840;
  static const double pagePadH = 24;
  static const double pagePadTop = 24;

  // ---------------------------------------------------------------------------
  // Typography (spec section 1)
  // ---------------------------------------------------------------------------

  // Bundled font as primary: rendering is identical on every
  // machine (an unbundled Inter primary made goldens depend on
  // whether the host happened to have Inter installed — CI did,
  // the recapture container did not, and they diverged).
  static const String _textFamily = 'Vazirmatn';
  static const List<String> _textFallback = <String>[
    'Inter',
    'Adwaita Sans',
    'Cantarell',
    // Server names carry ⭐ / ♾️ markers that must draw on Linux and in
    // headless goldens; the colour-emoji face supplies those glyphs.
    'Noto Color Emoji',
    // System emoji/symbol faces as deeper fallback (Windows ships
    // Segoe UI Emoji; Linux distros ship Noto Sans Symbols 2).
    'Segoe UI Emoji',
    'Noto Sans Symbols 2',
  ];
  static const String _monoFamily = 'JetBrains Mono';
  static const List<String> _monoFallback = <String>[
    'Adwaita Mono',
    // Log lines quote server names verbatim (emoji markers included):
    // JetBrains Mono has no emoji, so fall back for those glyphs rather
    // than stripping anything from the text.
    'Noto Color Emoji',
    'Vazirmatn',
    'Segoe UI Emoji',
    'Noto Sans Symbols 2',
  ];

  TextStyle _style({
    required double size,
    required FontWeight weight,
    double? height,
    Color? color,
    bool mono = false,
    bool tabular = false,
    String? fontFamily,
  }) {
    return TextStyle(
      fontSize: size,
      fontWeight: weight,
      height: height,
      color: color,
      fontFamily: fontFamily ?? (mono ? _monoFamily : _textFamily),
      fontFamilyFallback: mono ? _monoFallback : _textFallback,
      fontFeatures:
          tabular ? const <FontFeature>[FontFeature.tabularFigures()] : null,
    );
  }

  TextStyle get pageTitle => _style(
        size: 20,
        weight: FontWeight.w600,
        height: 28 / 20,
        color: _textPrimary,
      );

  /// Direction-B screen title (20 / w600).
  TextStyle get title => pageTitle;

  /// Tiny section label: 11px, secondary, sentence case (not uppercase).
  TextStyle get sectionLabel => _style(
        size: 11,
        weight: FontWeight.w600,
        height: 14 / 11,
        color: _textSecondary,
      );

  TextStyle get rowTitle => _style(
        size: 13,
        weight: FontWeight.w500,
        height: 18 / 13,
        color: _textPrimary,
      );

  TextStyle get body => _style(
        size: 13,
        weight: FontWeight.w400,
        height: 18 / 13,
        color: _textPrimary,
      );

  /// Body copy with emphasis (spec: body 13/w600).
  TextStyle get bodyStrong => _style(
        size: 13,
        weight: FontWeight.w600,
        height: 18 / 13,
        color: _textPrimary,
      );

  TextStyle get caption => _style(
        size: 12,
        weight: FontWeight.w400,
        height: 16 / 12,
        color: _textSecondary,
      );

  /// The one tag style: caption 12, surfaceMuted background, secondary text.
  TextStyle get tagText => _style(
        size: 12,
        weight: FontWeight.w400,
        height: 16 / 12,
        color: _textSecondary,
      );

  /// Monospace 12 for logs, hostnames and numeric stats.
  TextStyle get monoCaption => _style(
        size: 12,
        weight: FontWeight.w400,
        height: 16 / 12,
        color: _textSecondary,
        mono: true,
        tabular: true,
      );

  /// Monospace 13 / w600 for the Home stat values.
  TextStyle get monoStat => _style(
        size: 13,
        weight: FontWeight.w600,
        height: 18 / 13,
        color: _textPrimary,
        mono: true,
        tabular: true,
      );

  /// Numeric stats: 20 semibold with tabular figures.
  TextStyle get statValue => _style(
        size: 20,
        weight: FontWeight.w600,
        height: 24 / 20,
        color: _textPrimary,
        tabular: true,
      );

  /// Card title (e.g. the connection status): 14 semibold.
  TextStyle get statusTitle => _style(
        size: 14,
        weight: FontWeight.w600,
        height: 18 / 14,
        color: _textPrimary,
      );

  TextStyle get chipText => _style(
        size: 11.5,
        weight: FontWeight.w500,
      );

  TextStyle get logText => _style(
        size: 12,
        weight: FontWeight.w400,
        color: _textPrimary,
        mono: true,
      );

  TextStyle get buttonText => _style(
        size: 13,
        weight: FontWeight.w500,
      );

  // ---------------------------------------------------------------------------
  // ThemeExtension plumbing
  // ---------------------------------------------------------------------------

  static ConnectiveTheme of(BuildContext context) {
    final theme = Theme.of(context);
    // The desktop app always installs the extension, but widget tests and
    // isolated previews may mount a bare MaterialApp. Fall back to the
    // matching palette instead of crashing so shared widgets stay usable.
    return theme.extension<ConnectiveTheme>() ??
        (theme.brightness == Brightness.dark
            ? ConnectiveTheme.dark()
            : ConnectiveTheme.light());
  }

  @override
  ConnectiveTheme copyWith({
    Color? bg,
    Color? sidebar,
    Color? surface,
    Color? surfaceHover,
    Color? surfacePressed,
    Color? surfaceSelected,
    Color? border,
    Color? divider,
    Color? textPrimary,
    Color? textSecondary,
    Color? textTertiary,
    Color? accent,
    Color? accentHover,
    Color? accentPressed,
    Color? accentTint,
    Color? accentBorder,
    Color? onAccent,
    Color? success,
    Color? successTint,
    Color? warning,
    Color? warningTint,
    Color? warningBorder,
    Color? danger,
    Color? dangerTint,
    Color? neutralChip,
    Color? favorite,
    Color? chartDown,
    Color? chartUp,
    Color? scrim,
    Color? switchOff,
    Color? switchKnob,
  }) {
    return ConnectiveTheme._(
      bg: bg ?? _bg,
      sidebar: sidebar ?? _sidebar,
      surface: surface ?? _surface,
      surfaceHover: surfaceHover ?? _surfaceHover,
      surfacePressed: surfacePressed ?? _surfacePressed,
      surfaceSelected: surfaceSelected ?? _surfaceSelected,
      border: border ?? _border,
      divider: divider ?? _divider,
      textPrimary: textPrimary ?? _textPrimary,
      textSecondary: textSecondary ?? _textSecondary,
      textTertiary: textTertiary ?? _textTertiary,
      accent: accent ?? _accent,
      accentHover: accentHover ?? _accentHover,
      accentPressed: accentPressed ?? _accentPressed,
      accentTint: accentTint ?? _accentTint,
      accentBorder: accentBorder ?? _accentBorder,
      onAccent: onAccent ?? _onAccent,
      success: success ?? _success,
      successTint: successTint ?? _successTint,
      warning: warning ?? _warning,
      warningTint: warningTint ?? _warningTint,
      warningBorder: warningBorder ?? _warningBorder,
      danger: danger ?? _danger,
      dangerTint: dangerTint ?? _dangerTint,
      neutralChip: neutralChip ?? _neutralChip,
      favorite: favorite ?? _favorite,
      chartDown: chartDown ?? _chartDown,
      chartUp: chartUp ?? _chartUp,
      scrim: scrim ?? _scrim,
      switchOff: switchOff ?? _switchOff,
      switchKnob: switchKnob ?? _switchKnob,
    );
  }

  @override
  ConnectiveTheme lerp(covariant ConnectiveTheme? other, double t) {
    if (other == null) return this;
    return ConnectiveTheme._(
      bg: Color.lerp(_bg, other._bg, t)!,
      sidebar: Color.lerp(_sidebar, other._sidebar, t)!,
      surface: Color.lerp(_surface, other._surface, t)!,
      surfaceHover: Color.lerp(_surfaceHover, other._surfaceHover, t)!,
      surfacePressed: Color.lerp(_surfacePressed, other._surfacePressed, t)!,
      surfaceSelected: Color.lerp(_surfaceSelected, other._surfaceSelected, t)!,
      border: Color.lerp(_border, other._border, t)!,
      divider: Color.lerp(_divider, other._divider, t)!,
      textPrimary: Color.lerp(_textPrimary, other._textPrimary, t)!,
      textSecondary: Color.lerp(_textSecondary, other._textSecondary, t)!,
      textTertiary: Color.lerp(_textTertiary, other._textTertiary, t)!,
      accent: Color.lerp(_accent, other._accent, t)!,
      accentHover: Color.lerp(_accentHover, other._accentHover, t)!,
      accentPressed: Color.lerp(_accentPressed, other._accentPressed, t)!,
      accentTint: Color.lerp(_accentTint, other._accentTint, t)!,
      accentBorder: Color.lerp(_accentBorder, other._accentBorder, t)!,
      onAccent: Color.lerp(_onAccent, other._onAccent, t)!,
      success: Color.lerp(_success, other._success, t)!,
      successTint: Color.lerp(_successTint, other._successTint, t)!,
      warning: Color.lerp(_warning, other._warning, t)!,
      warningTint: Color.lerp(_warningTint, other._warningTint, t)!,
      warningBorder: Color.lerp(_warningBorder, other._warningBorder, t)!,
      danger: Color.lerp(_danger, other._danger, t)!,
      dangerTint: Color.lerp(_dangerTint, other._dangerTint, t)!,
      neutralChip: Color.lerp(_neutralChip, other._neutralChip, t)!,
      favorite: Color.lerp(_favorite, other._favorite, t)!,
      chartDown: Color.lerp(_chartDown, other._chartDown, t)!,
      chartUp: Color.lerp(_chartUp, other._chartUp, t)!,
      scrim: Color.lerp(_scrim, other._scrim, t)!,
      switchOff: Color.lerp(_switchOff, other._switchOff, t)!,
      switchKnob: Color.lerp(_switchKnob, other._switchKnob, t)!,
    );
  }

  // ---------------------------------------------------------------------------
  // ThemeData builders
  // ---------------------------------------------------------------------------

  static ThemeData buildLightTheme({String accent = ''}) => _build(
      ConnectiveTheme.light()._withAccent(accent, Brightness.light),
      Brightness.light);

  static ThemeData buildDarkTheme({String accent = ''}) => _build(
      ConnectiveTheme.dark()._withAccent(accent, Brightness.dark),
      Brightness.dark,
      primaryContainer: AppAccent.fromKey(accent).light);

  ConnectiveTheme _withAccent(String name, Brightness brightness) {
    final choice = AppAccent.fromKey(name);
    if (choice == AppAccent.blue) return this;
    final color = choice.color(brightness);
    return copyWith(
      accent: color,
      accentHover: Color.lerp(color, Colors.white, .14),
      accentPressed: Color.lerp(color, Colors.black, .12),
      accentTint: Color.alphaBlend(color.withValues(alpha: .12), _surface),
      accentBorder: Color.alphaBlend(color.withValues(alpha: .4), _surface),
      chartDown: color,
    );
  }

  /// Edge-to-edge system chrome: transparent status bar over the canvas and a
  /// surface-coloured navigation bar whose icon brightness matches the theme.
  static SystemUiOverlayStyle systemUiOverlay(ConnectiveTheme t) {
    final light = t.bg.computeLuminance() > 0.5;
    return SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: light ? Brightness.dark : Brightness.light,
      statusBarBrightness: light ? Brightness.light : Brightness.dark,
      systemNavigationBarColor: t.surface,
      systemNavigationBarDividerColor: t.border,
      systemNavigationBarIconBrightness:
          light ? Brightness.dark : Brightness.light,
      systemStatusBarContrastEnforced: false,
      systemNavigationBarContrastEnforced: false,
    );
  }

  static ThemeData _build(ConnectiveTheme t, Brightness brightness,
      {Color? primaryContainer}) {
    final scheme = brightness == Brightness.dark
        ? ColorScheme.dark(
            primary: t.accent,
            primaryContainer: primaryContainer,
            onPrimary: t.onAccent,
            secondary: t.accent,
            onSecondary: t.onAccent,
            surface: t.surface,
            onSurface: t.textPrimary,
            surfaceContainerHighest: t.surfaceHover,
            error: t.danger,
            onError: t.onAccent,
            outline: t.border,
            outlineVariant: t.divider,
          )
        : ColorScheme.light(
            primary: t.accent,
            onPrimary: t.onAccent,
            secondary: t.accent,
            onSecondary: t.onAccent,
            surface: t.surface,
            onSurface: t.textPrimary,
            surfaceContainerHighest: t.surfaceHover,
            error: t.danger,
            onError: t.onAccent,
            outline: t.border,
            outlineVariant: t.divider,
          );

    const buttonTextStyle = TextStyle(
      fontSize: fs13,
      fontWeight: FontWeight.w500,
      fontFamily: _textFamily,
      fontFamilyFallback: _textFallback,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      fontFamily: _textFamily,
      fontFamilyFallback: _textFallback,
      scaffoldBackgroundColor: t.bg,
      canvasColor: t.bg,
      extensions: <ThemeExtension<dynamic>>[t],
      splashFactory: NoSplash.splashFactory,
      dividerColor: t.divider,
      hoverColor: t.surfaceHover,
      highlightColor: t.surfacePressed,
      visualDensity: VisualDensity.standard,
      iconTheme: IconThemeData(color: t.textSecondary, size: iconSize),
      textTheme: TextTheme(
        titleLarge: t.pageTitle,
        titleMedium: t.rowTitle,
        titleSmall: t.rowTitle,
        bodyLarge: t.body,
        bodyMedium: t.body,
        bodySmall: t.caption,
        labelLarge: t.buttonText,
        labelMedium: t.chipText,
        labelSmall: t.caption,
      ),
      dividerTheme: DividerThemeData(
        color: t.divider,
        thickness: 1,
        space: 1,
      ),
      cardTheme: CardThemeData(
        color: t.surface,
        elevation: 0,
        margin: const EdgeInsets.symmetric(vertical: s6),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rLg),
          side: BorderSide(color: t.border, width: 1),
        ),
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: t.surface,
        isDense: true,
        hintStyle: TextStyle(
          color: t.textTertiary,
          fontSize: fs13,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
        labelStyle: TextStyle(
          color: t.textSecondary,
          fontSize: fs13,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
        floatingLabelStyle: TextStyle(
          color: t.accent,
          fontSize: fs13,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
        errorStyle: TextStyle(
          color: t.danger,
          fontSize: fs12,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: s12, vertical: s12),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: BorderSide(color: t.border, width: 1),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: BorderSide(color: t.border, width: 1),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: BorderSide(color: t.accent, width: 1.5),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: BorderSide(color: t.danger, width: 1),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: BorderSide(color: t.danger, width: 1.5),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(rMd),
          borderSide: BorderSide(
            color: t.border.withValues(alpha: 0.45),
            width: 1,
          ),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return t.accent.withValues(alpha: 0.45);
            }
            if (states.contains(WidgetState.pressed)) return t.accentPressed;
            if (states.contains(WidgetState.hovered)) return t.accentHover;
            return t.accent;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return t.onAccent.withValues(alpha: 0.45);
            }
            return t.onAccent;
          }),
          overlayColor: WidgetStateProperty.all(Colors.transparent),
          elevation: WidgetStateProperty.all(0),
          shadowColor: WidgetStateProperty.all(Colors.transparent),
          textStyle: WidgetStateProperty.all(buttonTextStyle),
          padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: s14, vertical: s8),
          ),
          minimumSize: WidgetStateProperty.all(const Size(0, controlHeight)),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rMd)),
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: ButtonStyle(
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return t.textTertiary.withValues(alpha: 0.45);
            }
            return t.textPrimary;
          }),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return t.surface.withValues(alpha: 0.45);
            }
            if (states.contains(WidgetState.pressed)) return t.surfacePressed;
            if (states.contains(WidgetState.hovered)) return t.surfaceHover;
            return t.surface;
          }),
          overlayColor: WidgetStateProperty.all(Colors.transparent),
          side: WidgetStateProperty.resolveWith((states) {
            return BorderSide(
              color: states.contains(WidgetState.disabled)
                  ? t.border.withValues(alpha: 0.45)
                  : t.border,
              width: 1,
            );
          }),
          elevation: WidgetStateProperty.all(0),
          textStyle: WidgetStateProperty.all(buttonTextStyle),
          padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: s14, vertical: s8),
          ),
          minimumSize: WidgetStateProperty.all(const Size(0, controlHeight)),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rMd)),
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: ButtonStyle(
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return t.textTertiary.withValues(alpha: 0.45);
            }
            if (states.contains(WidgetState.hovered)) return t.accentHover;
            return t.accent;
          }),
          overlayColor: WidgetStateProperty.all(Colors.transparent),
          elevation: WidgetStateProperty.all(0),
          textStyle: WidgetStateProperty.all(buttonTextStyle),
          padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: s8, vertical: s8),
          ),
          minimumSize: WidgetStateProperty.all(const Size(0, controlHeight)),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rMd)),
          ),
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: ButtonStyle(
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return t.textTertiary.withValues(alpha: 0.45);
            }
            if (states.contains(WidgetState.hovered)) return t.textPrimary;
            return t.textSecondary;
          }),
          overlayColor: WidgetStateProperty.all(Colors.transparent),
          iconSize: WidgetStateProperty.all(iconSize),
          minimumSize:
              WidgetStateProperty.all(const Size(controlHeight, controlHeight)),
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rSm)),
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return t.textTertiary.withValues(alpha: 0.45);
          }
          if (states.contains(WidgetState.selected)) return t.onAccent;
          return t.surface;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return t.switchOff.withValues(alpha: 0.45);
          }
          if (states.contains(WidgetState.selected)) return t.accent;
          return t.switchOff;
        }),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
        overlayColor: WidgetStateProperty.all(Colors.transparent),
      ),
      radioTheme: RadioThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return t.textTertiary.withValues(alpha: 0.45);
          }
          if (states.contains(WidgetState.selected)) return t.accent;
          return t.textTertiary;
        }),
        overlayColor: WidgetStateProperty.all(Colors.transparent),
      ),
      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.disabled)) {
            return t.textTertiary.withValues(alpha: 0.45);
          }
          if (states.contains(WidgetState.selected)) return t.accent;
          return Colors.transparent;
        }),
        checkColor: WidgetStateProperty.all(t.onAccent),
        side: BorderSide(color: t.border, width: 1.5),
        shape:
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(rCheck)),
        overlayColor: WidgetStateProperty.all(Colors.transparent),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: t.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shadowColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rXl),
          side: BorderSide(color: t.border, width: 1),
        ),
        titleTextStyle: TextStyle(
          color: t.textPrimary,
          fontSize: fs16,
          fontWeight: FontWeight.w600,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
        contentTextStyle: TextStyle(
          color: t.textSecondary,
          fontSize: fs13,
          height: 18 / 13,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: t.surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shadowColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rMd),
          side: BorderSide(color: t.border, width: 1),
        ),
        textStyle: TextStyle(
          color: t.textPrimary,
          fontSize: fs13,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(rPill),
          border: Border.all(color: t.border, width: 1),
        ),
        textStyle: TextStyle(
          color: t.textPrimary,
          fontSize: fs12,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
        padding: const EdgeInsets.symmetric(horizontal: s8, vertical: s4),
        waitDuration: ConnectiveMotion.tooltipWait,
        exitDuration: ConnectiveMotion.tooltipFade,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: t.accent,
        linearTrackColor: t.neutralChip,
        circularTrackColor: t.neutralChip,
        linearMinHeight: 4,
      ),
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStateProperty.all(t.border),
        radius: const Radius.circular(rPill),
        thickness: WidgetStateProperty.all(6),
      ),
      snackBarTheme: SnackBarThemeData(
        showCloseIcon: true,
        closeIconColor: t.textSecondary,
        backgroundColor: t.surface,
        contentTextStyle: TextStyle(
          color: t.textPrimary,
          fontSize: fs13,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(rMd),
          side: BorderSide(color: t.border, width: 1),
        ),
        behavior: SnackBarBehavior.floating,
        insetPadding: const EdgeInsets.all(s16),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: t.bg,
        surfaceTintColor: Colors.transparent,
        foregroundColor: t.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleSpacing: s16,
        titleTextStyle: TextStyle(
          color: t.textPrimary,
          fontSize: fs20,
          fontWeight: FontWeight.w600,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: t.sidebar,
        selectedIconTheme: IconThemeData(color: t.accent, size: 18),
        unselectedIconTheme: IconThemeData(color: t.textSecondary, size: 18),
        selectedLabelTextStyle: TextStyle(
          color: t.accent,
          fontSize: fs13,
          fontWeight: FontWeight.w500,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
        unselectedLabelTextStyle: TextStyle(
          color: t.textSecondary,
          fontSize: fs13,
          fontWeight: FontWeight.w500,
          fontFamily: _textFamily,
          fontFamilyFallback: _textFallback,
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: t.surface,
        indicatorColor: t.surfaceMuted,
        elevation: 0,
        height: navBarHeight,
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          return TextStyle(
            fontSize: navLabelSize,
            fontWeight: FontWeight.w500,
            color: states.contains(WidgetState.selected)
                ? t.textPrimary
                : t.textSecondary,
            fontFamily: _textFamily,
            fontFamilyFallback: _textFallback,
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          return IconThemeData(
            size: navIconSize,
            color: states.contains(WidgetState.selected)
                ? t.textPrimary
                : t.textSecondary,
          );
        }),
      ),
      bottomNavigationBarTheme: BottomNavigationBarThemeData(
        backgroundColor: t.surface,
        selectedItemColor: t.textPrimary,
        unselectedItemColor: t.textSecondary,
        selectedLabelStyle: const TextStyle(
          fontSize: navLabelSize,
          fontWeight: FontWeight.w500,
        ),
        unselectedLabelStyle: const TextStyle(fontSize: navLabelSize),
        type: BottomNavigationBarType.fixed,
        elevation: 0,
      ),
      searchBarTheme: SearchBarThemeData(
        backgroundColor: WidgetStateProperty.all(t.surface),
        overlayColor: WidgetStateProperty.all(Colors.transparent),
        side: WidgetStateProperty.resolveWith((states) {
          return BorderSide(
            color: states.contains(WidgetState.focused) ? t.accent : t.border,
            width: states.contains(WidgetState.focused) ? 1.5 : 1,
          );
        }),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(rMd)),
        ),
        hintStyle: WidgetStateProperty.all(
          TextStyle(
            color: t.textTertiary,
            fontSize: fs13,
            fontFamily: _textFamily,
            fontFamilyFallback: _textFallback,
          ),
        ),
        textStyle: WidgetStateProperty.all(
          TextStyle(
            color: t.textPrimary,
            fontSize: fs13,
            fontFamily: _textFamily,
            fontFamilyFallback: _textFallback,
          ),
        ),
        elevation: WidgetStateProperty.all(0),
        constraints: const BoxConstraints(minHeight: 36),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Legacy compatibility aliases.
  //
  // legacy-compat, do not use in new code. They exist only so older screens
  // keep compiling while they are migrated to `ConnectiveTheme.of(context)`.
  // ---------------------------------------------------------------------------

  // Legacy surfaces — re-pointed at the Direction-B dark values.
  static const Color background = Color(0xFF0E1014);
  static const Color surface = Color(0xFF151821);
  static const Color surfaceElevated = Color(0xFF1D2029);
  static const Color surfaceHigh = Color(0xFF262932);
  static const Color border = Color(0xFF232733);
  static const Color borderSubtle = Color(0xFF232733);

  // Legacy type colours.
  static const Color textPrimary = Color(0xFFE8EAF0);
  static const Color textSecondary = Color(0xFFA3AABA);
  static const Color textMuted = Color(0xFF7C8497);

  // Legacy accent and status colours (dark bases from _make above).
  static const Color accent = Color(0xFF4C86F0);
  static const Color accentHover = Color(0xFF6398F3);
  static const Color accentDim = Color(0xFF192132);
  static const Color onAccent = Color(0xFFFFFFFF);
  static const Color success = Color(0xFF27C87E);
  static const Color warning = Color(0xFFF2A915);
  static const Color danger = Color(0xFFDF6F6F);
  static const Color info = Color(0xFF4C86F0);

  // Legacy aliases kept so call sites don't churn.
  static const Color surface2 = surfaceElevated;
  static const Color accentSoft = accentDim;

  static const double radius = 14;
  static const double radiusSmall = 8;
  static const double radiusLarge = 16;
  static const double pad = 22;
  static const double gap = 10;

  // ---------------------------------------------------------------------------
  // Formatting helpers
  // ---------------------------------------------------------------------------

  static String rate(int bps) {
    if (bps <= 0) return '—';
    if (bps < 1024) return '$bps B/s';
    if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(1)} KB/s';
    return '${(bps / 1048576).toStringAsFixed(1)} MB/s';
  }

  static String total(int bytes) {
    if (bytes <= 0) return '—';
    if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    if (bytes < 1073741824) {
      return '${(bytes / 1048576).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1073741824).toStringAsFixed(2)} GB';
  }

  static String duration(int ms) {
    if (ms <= 0) return '—';
    final s = ms ~/ 1000;
    final h = s ~/ 3600, m = (s % 3600) ~/ 60, sec = s % 60;
    if (h > 0) return '${h}h ${m}m';
    if (m > 0) return '${m}m ${sec}s';
    return '${sec}s';
  }
}

/// Public instance accessors for [ConnectiveTheme]'s colour tokens.
///
/// These live in an extension because the legacy static compatibility aliases
/// (`ConnectiveTheme.surface`, `ConnectiveTheme.accent`, ...) occupy the same
/// names inside the class. Instance access (`theme.surface`) resolves here and
/// static access (`ConnectiveTheme.surface`) resolves to the legacy constant.
extension ConnectiveThemeTokens on ConnectiveTheme {
  Color get bg => _bg;
  Color get canvas => _bg;
  Color get sidebar => _sidebar;
  Color get surface => _surface;
  Color get surfaceMuted => _neutralChip;
  Color get surfaceHover => _surfaceHover;
  Color get surfacePressed => _surfacePressed;
  Color get surfaceSelected => _surfaceSelected;
  Color get border => _border;
  Color get hairline => _border;
  Color get divider => _divider;
  Color get textPrimary => _textPrimary;
  Color get textSecondary => _textSecondary;
  Color get textTertiary => _textTertiary;
  Color get accent => _accent;
  Color get accentHover => _accentHover;
  Color get accentPressed => _accentPressed;
  Color get accentTint => _accentTint;

  /// Accent at ~40% alpha: the 1px border for selected/inset highlights.
  Color get accentBorder => _accentBorder;
  Color get onAccent => _onAccent;
  Color get success => _success;
  Color get successTint => _successTint;
  Color get warning => _warning;
  Color get warningTint => _warningTint;
  Color get warningBorder => _warningBorder;
  Color get danger => _danger;
  Color get dangerTint => _dangerTint;
  Color get neutralChip => _neutralChip;
  Color get favorite => _favorite;
  Color get chartDown => _chartDown;
  Color get chartUp => _chartUp;
  Color get scrim => _scrim;
  Color get switchOff => _switchOff;
  Color get switchKnob => _switchKnob;

  /// Keyboard focus ring: 2px accent at 60% alpha (focus only, never
  /// used for the selected state).
  Color get focusRing => _accent.withValues(alpha: 0.60);
}

/// Motion tokens (spec section 9.1 and 9.2). Every duration and curve used by
/// the UI lives here so no screen hard-codes one. Call [ConnectiveMotion.dur]
/// to collapse a duration to zero when the platform asks for reduced motion.
class ConnectiveMotion {
  // 9.1 base scale.
  static const Duration fast = Duration(milliseconds: 120);
  static const Duration base = Duration(milliseconds: 180);
  static const Duration slow = Duration(milliseconds: 240);

  static const Curve standard = Curves.easeOutCubic;
  static const Curve enter = Cubic(0.05, 0.7, 0.1, 1.0);
  static const Curve exit = Cubic(0.3, 0.0, 0.8, 0.15);

  // Power button and status.
  static const Duration press = Duration(milliseconds: 90);
  static const Duration pressRelease = Duration(milliseconds: 120);
  static const Duration powerColor = Duration(milliseconds: 220);
  static const Duration iconSwap = Duration(milliseconds: 150);
  static const Duration ringFade = Duration(milliseconds: 120);
  static const Duration connectingRing = Duration(milliseconds: 1100);
  static const Duration ripple = Duration(milliseconds: 500);
  static const Duration failureCrossFade = Duration(milliseconds: 200);
  static const Duration statusSwitch = Duration(milliseconds: 150);
  static const Duration chipColor = Duration(milliseconds: 200);

  // Stats, chart and screens.
  static const Duration statTween = Duration(milliseconds: 400);
  static const Duration chartGlide = Duration(milliseconds: 200);
  static const Duration chartPeak = Duration(milliseconds: 200);
  static const Duration pageEnter = Duration(milliseconds: 120);
  static const Duration pageExit = Duration(milliseconds: 120);
  static const Duration sidebarPill = Duration(milliseconds: 200);

  // Lists and selection.
  static const Duration listEntrance = Duration(milliseconds: 420);
  static const Duration listRow = Duration(milliseconds: 180);
  static const Duration listStagger = Duration(milliseconds: 24);
  static const Duration filterSwitch = Duration(milliseconds: 120);
  static const Duration selection = Duration(milliseconds: 150);
  static const Duration radio = Duration(milliseconds: 140);
  static const Duration connectedChip = Duration(milliseconds: 120);
  static const Duration helperSwitch = Duration(milliseconds: 150);

  // Groups, dialogs and controls.
  static const Duration expand = Duration(milliseconds: 160);
  static const Duration expandChildren = Duration(milliseconds: 120);
  static const Duration expandDelay = Duration(milliseconds: 40);
  static const Duration chevron = Duration(milliseconds: 160);
  static const Duration quota = Duration(milliseconds: 400);
  static const Duration refresh = Duration(milliseconds: 800);
  static const Duration dialogScrim = Duration(milliseconds: 150);
  static const Duration dialogEnter = Duration(milliseconds: 140);
  static const Duration dialogExit = Duration(milliseconds: 120);
  static const Duration validation = Duration(milliseconds: 150);
  static const Duration switchThumb = Duration(milliseconds: 150);
  static const Duration checkbox = Duration(milliseconds: 120);

  // Banners, sticky bar, updates, logs and chrome.
  static const Duration bannerExpand = Duration(milliseconds: 160);
  static const Duration bannerFade = Duration(milliseconds: 160);
  static const Duration stickyBar = Duration(milliseconds: 160);
  static const Duration updateSwitch = Duration(milliseconds: 150);
  static const Duration checkDraw = Duration(milliseconds: 180);
  static const Duration logPulse = Duration(milliseconds: 2000);

  /// Stats refresh cadence while Home is visible.
  static const Duration statsPoll = Duration(seconds: 2);

  /// Diagnostics pull cadence on the debug viewer.
  static const Duration debugPoll = Duration(seconds: 1);
  static const Duration logRow = Duration(milliseconds: 120);
  static const Duration hover = Duration(milliseconds: 100);
  static const Duration focusRing = Duration(milliseconds: 100);
  static const Duration tooltipWait = Duration(milliseconds: 500);
  static const Duration tooltipFade = Duration(milliseconds: 100);
  static const Duration themeSwitch = Duration(milliseconds: 200);
  static const Duration scroll = Duration(milliseconds: 350);
  static const Duration progressFill = Duration(milliseconds: 200);

  /// Curves used by incidental motion (scrolling, progress, stats) that is not
  /// part of the 9.2 choreography but must still come from the motion class.
  static const Curve scrollCurve = Curves.easeOutCubic;
  static const Curve progressCurve = Curves.easeOutCubic;
  static const Curve logPulseCurve = Curves.easeInOut;
  static const Curve statCurve = Curves.easeOut;
  static const Curve linear = Curves.linear;

  // Distances (logical pixels) and scale factors for the motion choreography.
  static const double pageSlide = 6;
  static const double stickySlide = 6;
  static const double listRise = 8;
  static const double statusSlide = 4;
  static const double dialogScale = 0.97;
  static const double dialogSlide = 4;
  static const double powerPressScale = 0.97;
  static const double rippleScale = 1.3;
  static const double connectedChipScale = 0.92;
  static const double checkboxScale = 0.8;

  /// Returns [d], or [Duration.zero] when the platform asks for reduced motion.
  static Duration dur(BuildContext context, Duration d) {
    if (MediaQuery.of(context).disableAnimations) return Duration.zero;
    return d;
  }

  /// True when the platform asks for reduced motion.
  static bool reduced(BuildContext context) =>
      MediaQuery.maybeOf(context)?.disableAnimations ?? false;
}
