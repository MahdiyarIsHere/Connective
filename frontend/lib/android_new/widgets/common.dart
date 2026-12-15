import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../l10n/labels.dart';
import '../../widgets/guide_label.dart';
import '../theme/app_tokens.dart';

/// Keep the stationary blur transparent to taps on the modal barrier.
Future<T?> showStitchBottomDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) {
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: AppColors.background.withValues(alpha: 0.8),
    transitionDuration: MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 240),
    pageBuilder: (dialogContext, animation, secondaryAnimation) {
      return Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(
                child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 4, sigmaY: 4),
              child: const SizedBox.expand(),
            )),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: AnimatedBuilder(
              animation: animation,
              builder: (context, child) {
                final t = MediaQuery.disableAnimationsOf(context)
                    ? 1.0
                    : Curves.easeOutCubic.transform(animation.value);
                return Transform.translate(
                    offset: Offset(0, 36 * (1 - t)),
                    child: Transform.scale(
                        alignment: Alignment.bottomCenter,
                        scale: .97 + .03 * t,
                        child: Opacity(opacity: t, child: child)));
              },
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 448),
                  child: Material(
                    type: MaterialType.transparency,
                    child: Builder(builder: builder),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    },
  );
}

/// Tap/hover wrapper reproducing the Tailwind `hover:` / `active:scale-[..]`
/// / `transition-transform duration-state-change` behaviour without adding
/// any Ink ripple (the HTML has none).
class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    required this.child,
    this.onTap,
    this.scale = 0.98,
    this.enabled = true,
  });

  final Widget Function(BuildContext context, bool hovered, bool pressed) child;
  final VoidCallback? onTap;
  final double scale;
  final bool enabled;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable>
    with SingleTickerProviderStateMixin {
  bool _hovered = false;
  bool _pressed = false;
  late final _depth = AnimationController(
      value: 0,
      lowerBound: -.12,
      vsync: this,
      duration: const Duration(milliseconds: 85));

  void _press(bool down) {
    if (_pressed == down) return;
    setState(() => _pressed = down);
    if (MediaQuery.disableAnimationsOf(context)) {
      _depth.value = 0;
      return;
    }
    if (down) {
      _depth.forward();
    } else {
      _depth.animateBack(0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutBack);
    }
  }

  @override
  void dispose() {
    _depth.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) {
        setState(() => _hovered = false);
        _press(false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? widget.onTap : null,
        onTapCancel: widget.enabled ? () => _press(false) : null,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: widget.enabled ? (_) => _press(true) : null,
          onPointerUp: (_) => _press(false),
          onPointerCancel: (_) => _press(false),
          child: AnimatedBuilder(
            animation: _depth,
            builder: (context, child) {
              final depth =
                  widget.enabled && !MediaQuery.disableAnimationsOf(context)
                      ? _depth.value
                      : 0.0;
              return Transform.translate(
                  offset: Offset(0, depth * 1.5),
                  child: Transform.scale(
                      scale: 1 + (widget.scale - 1) * depth, child: child));
            },
            child: widget.child(context, _hovered, widget.enabled && _pressed),
          ),
        ),
      ),
    );
  }
}

/// 40x40 (or 32x32) circular icon button:
/// `rounded-full bg-surface-container-low border-on-surface/10
/// hover:border-primary/60 active:scale-[0.95]`.
class CircleIconButton extends StatelessWidget {
  const CircleIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.size = 40,
    this.iconSize = 18,
    this.background = AppColors.surfaceContainerLow,
    this.iconColor = AppColors.onSurface,
    this.borderAlpha = 0.1,
    this.hoverBorderPrimary = true,
    this.backgroundAlpha = 1,
    this.semanticLabel,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final double size;
  final double iconSize;
  final Color background;
  final Color iconColor;
  final double borderAlpha;
  final bool hoverBorderPrimary;
  final double backgroundAlpha;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    // The port accepted semanticLabel but never emitted it; wrap so
    // icon-only buttons are labelled (and findable) in semantics.
    return Semantics(
      button: true,
      label: semanticLabel ?? '',
      child: Pressable(
        onTap: onTap,
        scale: 0.95,
        child: (context, hovered, pressed) {
          return AnimatedContainer(
            duration: AppMotion.stateChange,
            curve: AppMotion.stateChangeCurve,
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: background.withValues(alpha: backgroundAlpha),
              shape: BoxShape.circle,
              border: Border.all(
                color: hovered && hoverBorderPrimary
                    ? AppColors.primary.withValues(alpha: 0.6)
                    : AppColors.onSurface.withValues(alpha: borderAlpha),
              ),
            ),
            child: Center(
              child: Icon(icon, size: iconSize, color: iconColor),
            ),
          );
        },
      ),
    );
  }
}

/// `badge-success`: dot + "Protected" — ONLY when actually
/// connected. Disconnected renders the honest neutral variant
/// ("Not protected"); the previous unconditional badge claimed
/// protection with no tunnel up.
class ProtectedBadge extends StatelessWidget {
  const ProtectedBadge({super.key, required this.connected});

  final bool connected;

  @override
  Widget build(BuildContext context) {
    final color = connected ? AppColors.tertiary : AppColors.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: 4,
      ),
      decoration: BoxDecoration(
        color: connected
            ? AppColors.tertiaryContainer.withValues(alpha: 0.2)
            : AppColors.surfaceVariant.withValues(alpha: 0.5),
        borderRadius: AppRadius.fullAll,
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Text(
            connected
                ? context.l10n.protectedBadge
                : context.l10n.notProtectedBadge,
            style: AppText.monoSm(color),
          ),
        ],
      ),
    );
  }
}

/// Store error banner for secondary screens (bug47): lastError was
/// only rendered on the dashboard, so failures on Settings/Updates
/// were invisible where they happened.
class ErrorBanner extends StatelessWidget {
  const ErrorBanner(
      {super.key, required this.message, required this.onDismiss});

  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      decoration: BoxDecoration(
        color: AppColors.errorContainer.withValues(alpha: 0.85),
        borderRadius: AppRadius.mdAll,
        border: Border.all(color: AppColors.error.withValues(alpha: 0.45)),
      ),
      child: Row(children: [
        Expanded(child: Text(message, style: AppText.bodySm(AppColors.error))),
        CloseButton(color: AppColors.error, onPressed: onDismiss),
      ]),
    );
  }
}

/// Sticky contextual header used by Settings and Updates:
/// `px-gutter-lg py-gutter-md bg-surface/85 backdrop-blur-md border-b`,
/// back circle button + headline-lg title + Protected badge.
class StitchTopHeader extends StatelessWidget {
  const StitchTopHeader({
    super.key,
    required this.title,
    required this.onBack,
    required this.connected,
    this.backLabel = 'Back',
  });

  final String title;
  final VoidCallback onBack;
  final String backLabel;

  /// Live tunnel state for the Protected badge (from the store at
  /// the call site; screens rebuild on store notifications).
  final bool connected;

  @override
  Widget build(BuildContext context) {
    return ClipRect(
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.md,
          ),
          decoration: BoxDecoration(
            color: AppColors.surface.withValues(alpha: 0.85),
            border: Border(
              bottom: BorderSide(
                color: AppColors.onSurface.withValues(alpha: 0.1),
              ),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Row(
                  children: [
                    CircleIconButton(
                      icon: Icons.arrow_back,
                      iconSize: 18,
                      onTap: onBack,
                      semanticLabel: backLabel,
                    ),
                    const SizedBox(width: AppSpacing.md),
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.headlineLg(AppColors.onSurface),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              ProtectedBadge(connected: connected),
            ],
          ),
        ),
      ),
    );
  }
}

/// Section heading: `font-label text-label-sm uppercase tracking-wider
/// text-on-surface-variant px-gutter-xs`.
class SectionHeading extends StatelessWidget {
  final SettingGuide? guide;
  const SectionHeading(
    this.text, {
    this.guide,
    super.key,
    this.paddingHorizontal = AppSpacing.xs,
  });

  final String text;
  final double paddingHorizontal;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: paddingHorizontal),
      child: GuideLabel(
        text,
        guide: guide,
        uppercase: true,
        style: AppText.labelSm(AppColors.onSurfaceVariant)
            .copyWith(letterSpacing: 0.6),
      ),
    );
  }
}

/// `bg-surface-container-low/80 border border-on-surface/10 rounded-md`
/// card used for every settings/updates group.
class StitchCard extends StatelessWidget {
  const StitchCard({
    super.key,
    required this.child,
    this.padding,
    this.clip = true,
    this.backgroundAlpha = 0.8,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final bool clip;
  final double backgroundAlpha;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: AppColors.surfaceContainerLow.withValues(alpha: backgroundAlpha),
        borderRadius: AppRadius.mdAll,
        border: Border.all(color: AppColors.onSurface.withValues(alpha: 0.1)),
      ),
      clipBehavior: clip ? Clip.hardEdge : Clip.none,
      child: child,
    );
  }
}

/// `divide-y divide-on-surface/10` — a 1px full-width divider.
class CardDivider extends StatelessWidget {
  const CardDivider({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 1,
      color: AppColors.onSurface.withValues(alpha: 0.1),
    );
  }
}

/// The custom radio dot: 20px circle, 2px border, 10px inner dot with the
/// `radioPop` keyframes (scale .4 -> 1.15 at 70% -> 1, 200ms).
class RadioDot extends StatefulWidget {
  const RadioDot({super.key, required this.selected});

  final bool selected;

  @override
  State<RadioDot> createState() => _RadioDotState();
}

class _RadioDotState extends State<RadioDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
      lowerBound: 0,
      upperBound: 1,
    );
    if (widget.selected) _controller.value = 1;
  }

  @override
  void didUpdateWidget(RadioDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected && !oldWidget.selected) {
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  double _popScale(double t) {
    if (t <= 0) return 0.4;
    if (t >= 1) return 1;
    if (t < 0.7) {
      final eased = AppMotion.radioPopCurve.transform(t / 0.7);
      return 0.4 + (1.15 - 0.4) * eased;
    }
    final eased = AppMotion.radioPopCurve.transform((t - 0.7) / 0.3);
    return 1.15 + (1 - 1.15) * eased;
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          width: 2,
          color: widget.selected
              ? Theme.of(context).colorScheme.primary
              : AppColors.outline,
        ),
      ),
      child: Center(
        child: widget.selected
            ? AnimatedBuilder(
                animation: _controller,
                builder: (context, child) {
                  return Transform.scale(
                    scale: MediaQuery.disableAnimationsOf(context)
                        ? 1
                        : _popScale(_controller.value),
                    child: child,
                  );
                },
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary,
                    shape: BoxShape.circle,
                  ),
                ),
              )
            : const SizedBox.shrink(),
      ),
    );
  }
}

/// A `radio-row`: title-md title + body-sm subtitle, selected row gets
/// `bg-primary-container/10`, hover `bg-surface-container/60`,
/// `active:scale-[0.99]`.
class RadioRow extends StatelessWidget {
  const RadioRow({
    super.key,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Pressable(
      onTap: onTap,
      scale: 0.99,
      child: (context, hovered, pressed) {
        return AnimatedContainer(
          duration: AppMotion.stateChange,
          curve: AppMotion.stateChangeCurve,
          padding: const EdgeInsets.all(AppSpacing.md),
          color: hovered
              ? AppColors.surfaceContainer.withValues(alpha: 0.6)
              : selected
                  ? Theme.of(context)
                      .colorScheme
                      .primaryContainer
                      .withValues(alpha: 0.1)
                  : Colors.transparent,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: RadioDot(selected: selected),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(localized(context, title),
                        style: AppText.titleMd(AppColors.onSurface)),
                    Text(
                      localized(context, subtitle),
                      style: AppText.bodySm(AppColors.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// The custom switch: `h-6 w-11 rounded-full`, 16px thumb at
/// translate-x-6 (on) / translate-x-1 (off), 200ms tab-slide.
class StitchSwitch extends StatelessWidget {
  const StitchSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.semanticLabel,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      toggled: value,
      label: semanticLabel,
      button: true,
      child: Pressable(
        scale: .95,
        onTap: () => onChanged(!value),
        child: (context, hovered, pressed) => AnimatedContainer(
          duration: AppMotion.stateChange,
          curve: AppMotion.stateChangeCurve,
          width: 44,
          height: 24,
          decoration: BoxDecoration(
            color: value
                ? Theme.of(context).colorScheme.primaryContainer
                : AppColors.surfaceContainerHighest,
            borderRadius: AppRadius.fullAll,
          ),
          child: Stack(
            children: [
              AnimatedPositioned(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : AppMotion.tabSlide,
                curve: Curves.easeOutBack,
                left: value ? 24 : 4,
                top: 4,
                child: AnimatedContainer(
                  duration: AppMotion.tabSlide,
                  curve: AppMotion.tabSlideCurve,
                  width: 16,
                  height: 16,
                  decoration: BoxDecoration(
                    color: value
                        ? AppColors.onPrimaryContainer
                        : AppColors.onSurfaceVariant,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Stagger the lift and settling of each section.
class EntranceSection extends StatefulWidget {
  const EntranceSection({super.key, required this.delay, required this.child});

  final Duration delay;
  final Widget child;

  @override
  State<EntranceSection> createState() => _EntranceSectionState();
}

class _EntranceSectionState extends State<EntranceSection>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 280),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _timer?.cancel();
      _controller.value = 1;
      return;
    }
    if (_controller.isCompleted) return;
    _timer ??= Timer(widget.delay, () {
      if (mounted) _controller.forward();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final t = AppMotion.stateChangeCurve.transform(_controller.value);
        return Opacity(
          opacity: t.clamp(0, 1),
          child: Transform.translate(
            offset: Offset(0, 18 * (1 - t)),
            child: Transform.scale(
                scale: .975 +
                    .025 * Curves.easeOutBack.transform(_controller.value),
                alignment: Alignment.topCenter,
                child: child),
          ),
        );
      },
      child: widget.child,
    );
  }
}

/// Search field used by the server list and the app picker:
/// leading search icon at left 10px, `pl-8` text, surface-dim fill.
class StitchSearchField extends StatelessWidget {
  const StitchSearchField({
    super.key,
    required this.hint,
    required this.onChanged,
    this.controller,
    this.fillAlpha = 0.85,
    this.borderAlpha = 0.1,
    this.verticalPadding = 4,
    this.textStyle,
  });

  final String hint;
  final ValueChanged<String> onChanged;
  final TextEditingController? controller;
  final double fillAlpha;
  final double borderAlpha;
  final double verticalPadding;
  final TextStyle? textStyle;

  @override
  Widget build(BuildContext context) {
    final borderColor = AppColors.onSurface.withValues(alpha: borderAlpha);
    return Stack(
      alignment: Alignment.centerLeft,
      children: [
        const Positioned(
          left: 10,
          child: Icon(
            Icons.search,
            size: 14,
            color: AppColors.onSurfaceVariant,
          ),
        ),
        TextField(
          controller: controller,
          onChanged: onChanged,
          style: textStyle ?? AppText.bodySm(AppColors.onSurface),
          cursorColor: AppColors.primary,
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: AppText.bodySm(AppColors.onSurfaceVariant),
            isDense: true,
            filled: true,
            fillColor: AppColors.surfaceDim.withValues(alpha: fillAlpha),
            contentPadding: EdgeInsets.only(
              left: 32,
              right: AppSpacing.sm,
              top: verticalPadding,
              bottom: verticalPadding,
            ),
            border: OutlineInputBorder(
              borderRadius: AppRadius.smAll,
              borderSide: BorderSide(color: borderColor),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: AppRadius.smAll,
              borderSide: BorderSide(color: borderColor),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: AppRadius.smAll,
              borderSide: const BorderSide(color: AppColors.primary),
            ),
          ),
        ),
      ],
    );
  }
}

/// Country flag rendered from the same SVG rects/circle as the markup
/// (viewBox 24x16 scaled to the widget size).
enum FlagKind { nl, tr, de, jp, unknown }

class Flag extends StatelessWidget {
  const Flag({
    super.key,
    required this.kind,
    this.width = 24,
    this.height = 16,
  });

  final FlagKind kind;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        borderRadius: AppRadius.xsAll,
        border: Border.all(color: AppColors.onSurface.withValues(alpha: 0.15)),
      ),
      clipBehavior: Clip.hardEdge,
      child: CustomPaint(
        size: Size(width, height),
        painter: _FlagPainter(kind),
      ),
    );
  }
}

class _FlagPainter extends CustomPainter {
  _FlagPainter(this.kind);

  final FlagKind kind;

  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 24;
    final sy = size.height / 16;
    void rect(double x, double y, double w, double h, Color color) {
      canvas.drawRect(
        Rect.fromLTWH(x * sx, y * sy, w * sx, h * sy),
        Paint()..color = color,
      );
    }

    void circle(double cx, double cy, double r, Color color) {
      canvas.drawCircle(
        Offset(cx * sx, cy * sy),
        r * sx,
        Paint()..color = color,
      );
    }

    switch (kind) {
      case FlagKind.nl:
        rect(0, 0, 24, 5.33, const Color(0xFFAE1C28));
        rect(0, 5.33, 24, 5.33, const Color(0xFFFFFFFF));
        rect(0, 10.66, 24, 5.34, const Color(0xFF21468B));
      case FlagKind.tr:
        rect(0, 0, 24, 16, const Color(0xFFE30A17));
        circle(9.5, 8, 4, const Color(0xFFFFFFFF));
        circle(10.7, 8, 3.2, const Color(0xFFE30A17));
        final star = Path()
          ..moveTo(14 * sx, 8 * sy)
          ..lineTo(15.5 * sx, 8.5 * sy)
          ..lineTo(14.6 * sx, 7.2 * sy)
          ..lineTo(14.6 * sx, 8.8 * sy)
          ..lineTo(15.5 * sx, 7.5 * sy)
          ..close();
        canvas.drawPath(star, Paint()..color = const Color(0xFFFFFFFF));
      case FlagKind.de:
        rect(0, 0, 24, 5.33, const Color(0xFF111111));
        rect(0, 5.33, 24, 5.33, const Color(0xFFDD0000));
        rect(0, 10.66, 24, 5.34, const Color(0xFFFFCE00));
      case FlagKind.jp:
        rect(0, 0, 24, 16, const Color(0xFFFFFFFF));
        circle(12, 8, 4.5, const Color(0xFFBC002D));
      case FlagKind.unknown:
        // Integration fallback for countries beyond the port's four
        // painted flags: a neutral chip, never a wrong flag.
        rect(0, 0, 24, 16, const Color(0xFF34363D));
    }
  }

  @override
  bool shouldRepaint(_FlagPainter oldDelegate) => oldDelegate.kind != kind;
}

/// Screen scaffold: background colour + the radial glow
/// `bg-[radial-gradient(ellipse_at_top,_rgba(37,99,235,X),_transparent_55%)]`
/// (plus the dashboard's extra bottom emerald glow when [bottomGlow]).
class StitchScaffold extends StatelessWidget {
  const StitchScaffold({
    super.key,
    required this.child,
    required this.topGlowAlpha,
    this.bottomGlow = false,
    this.maxWidth = 448,
  });

  final Widget child;
  final double topGlowAlpha;
  final bool bottomGlow;
  final double maxWidth;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      body: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          // Edge-to-edge on modern Android: without SafeArea the
          // dashboard header row draws under the status bar/cutout
          // and its buttons lose taps to the system bar.
          child: SafeArea(child: _PageMotion(child: child)),
        ),
      ),
    );
  }
}

class _PageMotion extends StatelessWidget {
  const _PageMotion({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final route = ModalRoute.of(context);
    final incoming = route?.animation ?? kAlwaysCompleteAnimation;
    final covering = route?.secondaryAnimation ?? kAlwaysDismissedAnimation;
    final direction = Directionality.of(context) == TextDirection.ltr ? 1 : -1;
    return AnimatedBuilder(
      animation: Listenable.merge([incoming, covering]),
      builder: (context, child) {
        final reduced = MediaQuery.disableAnimationsOf(context);
        final enter =
            reduced ? 0.0 : 1 - Curves.easeOutCubic.transform(incoming.value);
        final behind =
            reduced ? 0.0 : Curves.easeInOut.transform(covering.value);
        return Transform.translate(
            offset: Offset((22 * enter - 12 * behind) * direction, 0),
            child: Transform.scale(scale: 1 - .018 * behind, child: child));
      },
      child: child,
    );
  }
}

/// Back navigation matching the HTML `href`s: the Settings screen's back
/// button targets the dashboard, the Updates screen's back button targets
/// Settings. Pops when that screen is already underneath (the normal
/// Dashboard -> Settings -> Updates flow), otherwise replaces with it
/// (e.g. Dashboard -> Updates opened from the dashboard popover).
void backToNamed(
  BuildContext context,
  String route, {
  bool popIfPossible = true,
}) {
  final navigator = Navigator.of(context);
  if (popIfPossible && navigator.canPop()) {
    navigator.pop();
  } else {
    navigator.pushReplacementNamed(route);
  }
}
