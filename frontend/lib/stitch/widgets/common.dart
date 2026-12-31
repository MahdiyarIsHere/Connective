import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OverflowBoxFit;

import '../state.dart';
import '../../l10n/l10n_ext.dart';
import '../../l10n/labels.dart';
import '../../widgets/guide_label.dart';
import '../theme.dart';

/// Maps a Material Symbols ligature name (as used in the HTML) to its
/// Flutter Material icon. The HTML loads the Material Symbols Outlined
/// webfont; text like "dashboard" is the glyph name.
IconData iconFor(String name) {
  switch (name) {
    case 'all_inclusive':
      return Icons.all_inclusive;
    case 'dashboard':
      return Icons.dashboard;
    case 'alt_route':
      return Icons.alt_route;
    case 'tune':
      return Icons.tune;
    case 'terminal':
      return Icons.terminal;
    case 'shield':
      return Icons.shield_outlined;
    case 'restart_alt':
      return Icons.restart_alt;
    case 'dashboard_customize':
      return Icons.dashboard_customize_outlined;
    case 'touch_app':
      return Icons.touch_app_outlined;
    case 'autorenew':
      return Icons.autorenew;
    case 'sync':
      return Icons.sync;
    case 'add':
      return Icons.add;
    case 'speed':
      return Icons.speed_outlined;
    case 'star':
      return Icons.star;
    case 'star_outline':
      return Icons.star_outline;
    case 'check':
      return Icons.check;
    case 'search':
      return Icons.search;
    case 'public':
      return Icons.public;
    case 'account_tree':
      return Icons.account_tree_outlined;
    case 'straighten':
      return Icons.straighten;
    case 'dns':
      return Icons.dns_outlined;
    case 'laptop_mac':
      return Icons.laptop_mac;
    case 'block':
      return Icons.block;
    case 'link_off':
      return Icons.link_off;
    case 'call_split':
      return Icons.call_split;
    case 'filter_alt':
      return Icons.filter_alt_outlined;
    case 'refresh':
      return Icons.refresh;
    case 'info':
      return Icons.info_outline;
    case 'content_copy':
      return Icons.content_copy_outlined;
    case 'delete':
      return Icons.delete_outline;
    case 'visibility':
      return Icons.visibility_outlined;
    case 'visibility_off':
      return Icons.visibility_off_outlined;
    case 'drag_indicator':
      return Icons.drag_indicator;
    case 'arrow_back':
      return Icons.arrow_back;
    case 'arrow_forward':
      return Icons.arrow_forward;
    case 'move_to_inbox':
      return Icons.move_to_inbox_outlined;
    default:
      return Icons.circle_outlined;
  }
}

class MIcon extends StatelessWidget {
  final String name;
  final double size;
  final Color color;
  const MIcon(this.name, {super.key, required this.size, required this.color});

  @override
  Widget build(BuildContext context) =>
      Icon(iconFor(name), size: size, color: color);
}

Duration motionDuration(BuildContext context,
        [Duration duration = C.stateChange]) =>
    MediaQuery.disableAnimationsOf(context) ? Duration.zero : duration;

/// Keep the hit target fixed while the surface compresses under the pointer.
class MotionTap extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final double pressedScale;
  const MotionTap(
      {super.key,
      required this.child,
      required this.onTap,
      this.pressedScale = .96});

  @override
  State<MotionTap> createState() => _MotionTapState();
}

class _MotionTapState extends State<MotionTap> {
  bool _down = false;

  void _press(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onTap != null;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onTapCancel: enabled ? () => _press(false) : null,
      child: Listener(
        onPointerDown: enabled ? (_) => _press(true) : null,
        onPointerUp: (_) => _press(false),
        onPointerCancel: (_) => _press(false),
        child: AnimatedScale(
          scale: _down && enabled && !MediaQuery.disableAnimationsOf(context)
              ? widget.pressedScale
              : 1,
          duration: motionDuration(
              context, _down ? const Duration(milliseconds: 80) : C.tabSlide),
          curve: _down ? Curves.easeOut : Curves.easeOutBack,
          child: widget.child,
        ),
      ),
    );
  }
}

/// MouseRegion hover state builder (hover: variants in Tailwind).
class HoverBuilder extends StatefulWidget {
  final Widget Function(BuildContext context, bool hovered) builder;
  const HoverBuilder({super.key, required this.builder});

  @override
  State<HoverBuilder> createState() => _HoverBuilderState();
}

class _HoverBuilderState extends State<HoverBuilder> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: widget.builder(context, _hovered),
    );
  }
}

/// The switch used everywhere in the HTML:
/// `h-5 w-9 rounded-full`, on = bg-primary-container, thumb
/// `translate-x-4 bg-on-primary-container`, off = bg-surface-container-highest,
/// thumb `translate-x-0.5 bg-on-surface-variant`, 14px thumb, 120ms.
class ConnectiveSwitch extends StatelessWidget {
  final bool value;
  final VoidCallback? onChanged;
  final String? semanticsLabel;
  const ConnectiveSwitch(
      {super.key, required this.value, this.onChanged, this.semanticsLabel});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semanticsLabel,
      toggled: value,
      button: true,
      child: MotionTap(
        pressedScale: .91,
        onTap: onChanged,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: motionDuration(context),
            curve: C.easeStateChange,
            width: 36,
            height: 20,
            decoration: BoxDecoration(
              color:
                  value ? context.palette.accent : context.palette.neutralChip,
              borderRadius: BorderRadius.circular(C.rDefault),
            ),
            child: Stack(
              children: [
                AnimatedPositioned(
                  duration: motionDuration(context, C.tabSlide),
                  curve: Curves.easeOutBack,
                  left: value ? 16 : 2,
                  top: 3,
                  width: 14,
                  height: 14,
                  child: AnimatedContainer(
                    duration: motionDuration(context),
                    decoration: BoxDecoration(
                      color: value
                          ? context.palette.onAccent
                          : context.palette.textSecondary,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Grouped surface panel with a quiet border and consistent radius.
class Panel extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final bool danger;
  const Panel(
      {super.key,
      required this.child,
      this.padding = const EdgeInsets.all(20),
      this.danger = false});

  @override
  Widget build(BuildContext context) {
    final borderColor = danger
        ? context.palette.danger.withValues(alpha: 0.25)
        : context.palette.border;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: context.palette.surface,
        borderRadius: BorderRadius.circular(C.rLg),
        boxShadow: [
          BoxShadow(
              color: context.palette.scrim.withValues(
                  alpha: Theme.of(context).brightness == Brightness.dark
                      ? .13
                      : .035),
              offset: const Offset(0, 3),
              blurRadius: 10)
        ],
        border: Border.all(color: borderColor),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(C.rLg),
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

class SectionHeading extends StatelessWidget {
  final IconData icon;
  final String title;
  final SettingGuide? guide;
  const SectionHeading(this.icon, this.title, {super.key, this.guide});
  @override
  Widget build(BuildContext context) =>
      Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 19, color: context.palette.textSecondary),
        const SizedBox(width: 10),
        Flexible(
            child: GuideLabel(title,
                guide: guide,
                style: T.headlineMd(color: context.palette.textPrimary))),
      ]);
}

class InnerGroup extends StatelessWidget {
  final List<Widget> children;
  const InnerGroup({super.key, required this.children});
  @override
  Widget build(BuildContext context) => Column(children: [
        for (final row in children) ...[
          Divider(height: 1, color: context.palette.border),
          row
        ],
      ]);
}

/// Title + subtitle pair used in every settings/routing row.
class TitleSubtitle extends StatelessWidget {
  final SettingGuide? guide;
  final String title;
  final String subtitle;
  final bool monoSubtitle;
  const TitleSubtitle(
      {super.key,
      this.guide,
      required this.title,
      required this.subtitle,
      this.monoSubtitle = false});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        GuideLabel(title,
            guide: guide, style: T.titleMd(color: context.palette.textPrimary)),
        Text(localized(context, subtitle),
            style: monoSubtitle
                ? T.monoSm(color: context.palette.textSecondary)
                : T.bodySm(color: context.palette.textSecondary)),
      ],
    );
  }
}

/// Row with title/subtitle on the left and a control on the right:
/// px-gutter-md py-gutter-md flex items-center justify-between gap-gutter-md
class SettingRow extends StatelessWidget {
  final SettingGuide? guide;
  final String title;
  final String subtitle;
  final Widget trailing;
  final bool monoSubtitle;
  final IconData? icon;
  const SettingRow({
    super.key,
    this.guide,
    required this.title,
    required this.subtitle,
    required this.trailing,
    this.monoSubtitle = false,
    this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 2),
      child: Row(
        children: [
          if (icon != null) ...[
            Icon(icon, size: 18, color: context.palette.textSecondary),
            const SizedBox(width: C.md),
          ],
          Expanded(
              child: TitleSubtitle(
                  guide: guide,
                  title: title,
                  subtitle: subtitle,
                  monoSubtitle: monoSubtitle)),
          const SizedBox(width: C.md),
          trailing,
        ],
      ),
    );
  }
}

/// Radio option row (route/dns/split modes) with the exact JS toggle visuals.
class RadioOption extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final bool active;
  final VoidCallback onTap;
  final double verticalPadding;
  const RadioOption({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.active,
    required this.onTap,
    this.verticalPadding = C.md,
  });

  @override
  Widget build(BuildContext context) {
    return HoverBuilder(
      builder: (context, hovered) {
        return MotionTap(
          pressedScale: .985,
          onTap: onTap,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: AnimatedContainer(
              duration: motionDuration(context),
              curve: C.easeStateChange,
              width: double.infinity,
              color: active
                  ? context.palette.accentTint
                  : (hovered
                      ? context.palette.surfaceHover.withValues(alpha: 0.60)
                      : Colors.transparent),
              padding: EdgeInsets.symmetric(
                  horizontal: C.md, vertical: verticalPadding),
              child: Row(
                children: [
                  Icon(icon,
                      size: 18,
                      color: active
                          ? context.palette.accent
                          : context.palette.textSecondary),
                  const SizedBox(width: C.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(localized(context, title),
                            style:
                                T.titleMd(color: context.palette.textPrimary)),
                        Text(localized(context, subtitle),
                            style:
                                T.bodySm(color: context.palette.textSecondary)),
                      ],
                    ),
                  ),
                  // route-radio/dns-radio/split-radio: w-4 h-4 rounded-full
                  AnimatedContainer(
                    duration: motionDuration(context),
                    width: 16,
                    height: 16,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: active
                              ? context.palette.accent
                              : context.palette.textTertiary,
                          width: active ? 2 : 1),
                    ),
                    alignment: Alignment.center,
                    child: AnimatedScale(
                        scale: active ? 1 : 0,
                        duration: motionDuration(context, C.tabSlide),
                        curve: active ? Curves.easeOutBack : Curves.easeOut,
                        child: Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                                color: context.palette.accent,
                                shape: BoxShape.circle))),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Dark text input matching the HTML inputs.
class DarkTextField extends StatelessWidget {
  final TextEditingController? controller;
  final String? hint;
  final bool search;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;
  final double opacity;
  final bool number;
  const DarkTextField({
    super.key,
    this.controller,
    this.hint,
    this.search = false,
    this.keyboardType,
    this.onChanged,
    this.opacity = 0.75,
    this.number = false,
  });

  @override
  Widget build(BuildContext context) {
    return TextField(
      key: key,
      controller: controller,
      onChanged: onChanged,
      keyboardType: keyboardType,
      style: number
          ? T.monoMd(color: context.palette.textPrimary)
          : T.bodyMd(color: context.palette.textPrimary),
      textAlign: number ? TextAlign.right : TextAlign.start,
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: T.bodyMd(color: context.palette.textSecondary),
        filled: true,
        fillColor: context.palette.bg.withValues(alpha: opacity),
        isDense: true,
        contentPadding: EdgeInsets.only(
            left: search ? 36 : C.md, right: C.md, top: 6, bottom: 6),
        prefixIcon: search
            ? Padding(
                padding: const EdgeInsets.only(left: 10),
                child: Icon(Icons.search,
                    size: 15, color: context.palette.textSecondary),
              )
            : null,
        prefixIconConstraints: const BoxConstraints(minWidth: 0, minHeight: 0),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(C.rSm),
          borderSide: BorderSide(color: context.palette.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(C.rSm),
          borderSide: BorderSide(color: context.palette.accent),
        ),
      ),
    );
  }
}

/// Pill button variants from the HTML.
enum PillKind { primary, secondary, danger }

class PillButton extends StatefulWidget {
  final String label;
  final VoidCallback? onPressed;
  final PillKind kind;
  final IconData? icon;
  final Color? iconColor;
  final double? iconSize;
  final String? semanticsLabel;
  const PillButton({
    super.key,
    required this.label,
    this.onPressed,
    this.kind = PillKind.secondary,
    this.icon,
    this.iconColor,
    this.iconSize,
    this.semanticsLabel,
  });

  @override
  State<PillButton> createState() => _PillButtonState();
}

class _PillButtonState extends State<PillButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    Color bg;
    Color fg;
    Color border;
    switch (widget.kind) {
      case PillKind.primary:
        bg = _hovered
            ? context.palette.accent.withValues(alpha: 0.9)
            : context.palette.accent;
        fg = _hovered ? context.palette.onAccent : context.palette.onAccent;
        border = Colors.transparent;
      case PillKind.danger:
        bg = _hovered
            ? context.palette.danger
            : context.palette.danger.withValues(alpha: 0.8);
        fg = context.palette.onAccent;
        border = context.palette.danger.withValues(alpha: 0.45);
      case PillKind.secondary:
        bg = context.palette.surfacePressed;
        fg = context.palette.textPrimary;
        border = _hovered
            ? context.palette.accent.withValues(alpha: 0.6)
            : context.palette.textPrimary.withValues(alpha: 0.15);
    }
    final labelStyle =
        widget.kind == PillKind.secondary || widget.kind == PillKind.danger
            ? T.labelSm(color: fg)
            : T.labelLg(color: fg);
    return Semantics(
      label: localized(context, widget.semanticsLabel ?? widget.label),
      button: true,
      enabled: widget.onPressed != null,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: MotionTap(
          onTap: widget.onPressed,
          pressedScale: .97,
          child: AnimatedContainer(
            duration: motionDuration(context),
            curve: C.easeStateChange,
            padding: EdgeInsets.symmetric(
                horizontal: widget.kind == PillKind.primary ? C.lg : C.md,
                vertical: 6),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(C.rDefault),
              border: Border.all(color: border),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.icon != null) ...[
                  Icon(widget.icon,
                      size: widget.iconSize ?? 15,
                      color: widget.iconColor ?? fg),
                  const SizedBox(width: C.xs),
                ],
                Flexible(
                    child: Text(localized(context, widget.label),
                        style: labelStyle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// TUN pill in the header: shield + TUN ON/OFF + switch.
class TunPill extends StatelessWidget {
  final ConnectiveState state;
  const TunPill({super.key, required this.state});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) {
        final on = state.tunOn;
        return HoverBuilder(
          builder: (context, hovered) {
            return AnimatedContainer(
              duration: motionDuration(context),
              padding:
                  const EdgeInsets.symmetric(horizontal: C.md, vertical: 6),
              decoration: BoxDecoration(
                color: context.palette.surfaceHover.withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(C.rDefault),
                border: Border.all(
                    color: hovered
                        ? context.palette.accent.withValues(alpha: 0.6)
                        : context.palette.textPrimary.withValues(alpha: 0.15)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.shield_outlined,
                      size: 15, color: context.palette.accent),
                  const SizedBox(width: C.sm),
                  Text(on ? 'TUN ON' : 'TUN OFF',
                      style: T.monoMd(
                          color: on
                              ? context.palette.accent
                              : context.palette.textSecondary)),
                  const SizedBox(width: C.sm),
                  ConnectiveSwitch(
                      key: const Key('dash-tun-toggle'),
                      value: on,
                      semanticsLabel: 'Toggle TUN mode',
                      onChanged: state.toggleTun),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class NavEntry {
  final String label;
  final IconData icon;
  const NavEntry(this.label, this.icon);
}

const navEntries = <NavEntry>[
  NavEntry('Dashboard', Icons.dashboard),
  NavEntry('Routing', Icons.alt_route),
  NavEntry('Settings', Icons.tune),
  NavEntry('Logs', Icons.terminal),
];

/// One stationary rail for the entire desktop, including the preview.
class DesktopFrame extends StatefulWidget {
  final int currentIndex;
  final ConnectiveState state;
  final ValueChanged<int> onNavigate;
  final Widget child;
  const DesktopFrame(
      {super.key,
      required this.currentIndex,
      required this.state,
      required this.onNavigate,
      required this.child});
  @override
  State<DesktopFrame> createState() => _DesktopFrameState();
}

class _DesktopFrameState extends State<DesktopFrame>
    with SingleTickerProviderStateMixin {
  // One controller drives width + label opacity together (200ms,
  // ease-tab-slide), so they can never fight each other. It follows
  // state.sidebarExpanded only (set by the toggle button); there is
  // deliberately no hover expansion, so the rail stays exactly as
  // wide as the user left it.
  late final AnimationController _ctrl = AnimationController(
      vsync: this,
      duration: C.tabSlide,
      value: widget.state.sidebarExpanded ? 1 : 0);
  // Symmetric easing keeps collapse responsive when playing in reverse.
  late final _curve = _ctrl.drive(CurveTween(curve: Curves.easeInOutSine));
  bool _reduced = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = MediaQuery.disableAnimationsOf(context);
    _syncFromState();
  }

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_syncFromState);
  }

  @override
  void didUpdateWidget(covariant DesktopFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state != widget.state) {
      oldWidget.state.removeListener(_syncFromState);
      widget.state.addListener(_syncFromState);
      _syncFromState();
    }
  }

  void _syncFromState() {
    if (!mounted) return;
    if (_reduced) {
      final target = widget.state.sidebarExpanded ? 1.0 : 0.0;
      if (_ctrl.isAnimating || _ctrl.value != target) _ctrl.value = target;
      return;
    }
    if (widget.state.sidebarExpanded) {
      if (_ctrl.status != AnimationStatus.forward &&
          _ctrl.status != AnimationStatus.completed) {
        _ctrl.forward();
      }
    } else if (_ctrl.status != AnimationStatus.reverse &&
        _ctrl.status != AnimationStatus.dismissed) {
      _ctrl.reverse();
    }
  }

  void _toggle() {
    final v = !widget.state.sidebarExpanded;
    widget.state.sidebarExpanded = v;
    // Shell callback persists the choice (SharedPreferences), the
    // same pattern as trayMode; poke() also drives this animation.
    widget.state.onSidebarExpandedChanged?.call(v);
    widget.state.poke();
  }

  @override
  void dispose() {
    widget.state.removeListener(_syncFromState);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: ConnectiveBackground(
        child: AnimatedBuilder(
          animation: _curve,
          child: widget.child,
          builder: (context, content) {
            final rail = ConnectiveSidebar(
              t: _curve.value,
              currentIndex: widget.currentIndex,
              state: widget.state,
              onNavigate: widget.onNavigate,
            );
            return Stack(fit: StackFit.expand, children: [
              Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                rail,
                Expanded(child: content!),
              ]),
              // Hit-test the entire button, including the part outside the rail.
              Positioned(
                left: rail.width - 20,
                top: 49,
                child: HoverBuilder(builder: _edgeButton),
              ),
            ]);
          },
        ),
      ),
    );
  }

  Widget _edgeButton(BuildContext context, bool hovered) {
    final palette = context.palette;
    return AnimatedScale(
      scale: hovered && !_reduced ? 1.09 : 1,
      duration: motionDuration(context),
      curve: Curves.easeOutBack,
      child: IconButton(
        key: const Key('sidebar-toggle'),
        tooltip: widget.state.sidebarExpanded
            ? 'Collapse sidebar'
            : 'Expand sidebar',
        onPressed: _toggle,
        style: IconButton.styleFrom(
          fixedSize: const Size.square(36),
          minimumSize: const Size.square(36),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        icon: AnimatedContainer(
          duration: motionDuration(context),
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: hovered ? palette.accent : palette.surface,
            border:
                Border.all(color: hovered ? palette.accent : palette.border),
            boxShadow: [
              BoxShadow(
                color: palette.scrim.withValues(alpha: .13),
                offset: const Offset(0, 2),
                blurRadius: 5,
              ),
            ],
          ),
          child: Transform.rotate(
            angle: _curve.value * math.pi,
            child: Icon(
              Icons.chevron_right_rounded,
              size: 19,
              color: hovered ? palette.onAccent : palette.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

class ConnectiveSidebar extends StatelessWidget {
  final int currentIndex;
  final ConnectiveState state;
  final ValueChanged<int> onNavigate;
  final double t;
  const ConnectiveSidebar(
      {super.key,
      required this.currentIndex,
      required this.state,
      required this.onNavigate,
      required this.t});

  double get width => 64 + 160 * t;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: width,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: context.palette.surface,
          border: Border(right: BorderSide(color: context.palette.border)),
        ),
        child: ClipRect(
          child: Column(
            children: [
              Expanded(
                  child: SingleChildScrollView(
                      primary: false,
                      child: Padding(
                        padding: const EdgeInsets.all(C.md),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Image.asset('assets/peek.png',
                                    width: 38,
                                    height: 38,
                                    excludeFromSemantics: true),
                                SizedBox(width: C.md * t),
                                Expanded(
                                    child: Opacity(
                                        opacity: t,
                                        child: Text('Connective',
                                            maxLines: 1,
                                            overflow: TextOverflow.clip,
                                            style: T.headlineMd(
                                                color: context
                                                    .palette.textPrimary)))),
                              ],
                            ),
                            const SizedBox(height: C.xl),
                            Stack(children: [
                              Positioned.fill(
                                  child: _RailSelection(index: currentIndex)),
                              Column(children: [
                                for (var i = 0; i < navEntries.length; i++) ...[
                                  if (i > 0) const SizedBox(height: C.sm),
                                  _NavItem(
                                    entry: navEntries[i],
                                    active: i == currentIndex,
                                    labelOpacity: Interval(
                                            .10 + i * .09, .73 + i * .09,
                                            curve: Curves.easeOut)
                                        .transform(t),
                                    onTap: () => onNavigate(i),
                                  ),
                                ],
                              ]),
                            ]),
                          ],
                        ),
                      ))),
              ListenableBuilder(
                listenable: state,
                builder: (context, _) {
                  final s = state;
                  return Container(
                    margin: const EdgeInsets.all(C.sm),
                    padding: const EdgeInsets.all(C.sm),
                    decoration: BoxDecoration(
                      color:
                          context.palette.surfaceHover.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(C.rDefault),
                      border: Border.all(color: context.palette.border),
                    ),
                    child: Row(
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(left: 6),
                          child: AnimatedContainer(
                            duration: motionDuration(context),
                            width: 10,
                            height: 10,
                            decoration: BoxDecoration(
                              color: s.isConnected
                                  ? context.palette.success
                                  : context.palette.textTertiary,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                        const SizedBox(width: C.md),
                        Expanded(
                          child: Opacity(
                            opacity: t,
                            child: ClipRect(
                                child: OverflowBox(
                              alignment: Alignment.centerLeft,
                              fit: OverflowBoxFit.deferToChild,
                              // Keep the expanded text layout as the rail clips it.
                              minWidth: 162,
                              maxWidth: 162,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(s.activeNode,
                                      style: T.titleMd(
                                          color: context.palette.textPrimary),
                                      overflow: TextOverflow.ellipsis),
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          s.isReconnecting
                                              ? context.l10n.statusReconnecting
                                              : s.isConnected
                                                  ? 'Protected'
                                                  : 'Disconnected',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: T.monoSm(
                                              color: s.isConnected
                                                  ? context.palette.success
                                                  : context
                                                      .palette.textSecondary),
                                        ),
                                      ),
                                      const SizedBox(width: C.xs),
                                      Text('VLESS',
                                          style: T.monoSm(
                                              color: context
                                                  .palette.textSecondary)),
                                    ],
                                  ),
                                ],
                              ),
                            )),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Measure the actual rows so the highlight follows text scaling and rail width.
class _RailSelection extends StatelessWidget {
  final int index;
  const _RailSelection({required this.index});

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: LayoutBuilder(builder: (context, constraints) {
          final stride = (constraints.maxHeight + C.sm) / navEntries.length;
          return TweenAnimationBuilder<double>(
            tween: Tween(end: index.toDouble()),
            duration: motionDuration(context, C.liftDuration),
            curve: C.liftCurve,
            child: SizedBox(
              height: stride - C.sm,
              width: double.infinity,
              child: DecoratedBox(
                key: const Key('rail-selection'),
                decoration: BoxDecoration(
                  color: context.palette.accentTint,
                  borderRadius: BorderRadius.circular(C.rDefault),
                ),
              ),
            ),
            builder: (_, position, child) {
              final stretch = math.sin(position * math.pi).abs();
              return Align(
                alignment: Alignment.topCenter,
                child: Transform.translate(
                  offset: Offset(0, position * stride),
                  child: Transform.scale(
                      scaleX: 1 - .045 * stretch,
                      scaleY: 1 + .24 * stretch,
                      child: child),
                ),
              );
            },
          );
        }),
      );
}

class _NavItem extends StatelessWidget {
  final NavEntry entry;
  final bool active;
  final double labelOpacity;
  final VoidCallback onTap;
  const _NavItem(
      {required this.entry,
      required this.active,
      required this.labelOpacity,
      required this.onTap});

  @override
  Widget build(BuildContext context) {
    final label = localized(context, entry.label);
    return Semantics(
        button: true,
        selected: active,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: FocusableActionDetector(
            actions: {
              ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
                onTap();
                return null;
              })
            },
            child: HoverBuilder(
              builder: (context, hovered) {
                return MotionTap(
                  onTap: onTap,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: AnimatedContainer(
                      duration: motionDuration(context),
                      curve: C.easeStateChange,
                      padding: const EdgeInsets.symmetric(
                          vertical: 11, horizontal: 9),
                      decoration: BoxDecoration(
                        color: hovered && !active
                            ? context.palette.surfaceHover
                                .withValues(alpha: 0.70)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(C.rDefault),
                        border: Border.all(color: Colors.transparent),
                      ),
                      child: Row(
                        children: [
                          // Collapsed rail: the label is hidden, so name the
                          // destination on the icon instead.
                          Tooltip(
                              message: labelOpacity < .5 ? label : '',
                              child: AnimatedScale(
                                scale: hovered &&
                                        !MediaQuery.disableAnimationsOf(context)
                                    ? 1.1
                                    : 1,
                                duration: motionDuration(context),
                                curve: C.easeStateChange,
                                child: Icon(entry.icon,
                                    size: 18,
                                    color: active
                                        ? context.palette.accent
                                        : (hovered
                                            ? context.palette.textPrimary
                                            : context.palette.textSecondary)),
                              )),
                          SizedBox(width: C.md * labelOpacity),
                          Flexible(
                            child: Transform.translate(
                              offset: Offset(-9 * (1 - labelOpacity), 0),
                              child: Opacity(
                                opacity: labelOpacity,
                                child: Text(
                                  label,
                                  style: T.labelLg(
                                      color: active
                                          ? context.palette.textPrimary
                                          : (hovered
                                              ? context.palette.textPrimary
                                              : context.palette.textSecondary)),
                                  softWrap: false,
                                  overflow: TextOverflow.clip,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            )));
  }
}

/// Also supports single-page embeds without a parent desktop frame.
class ConnectivePageShell extends StatelessWidget {
  final int currentIndex;
  final String title;
  final ConnectiveState state;
  final ValueChanged<int> onNavigate;
  final List<Widget> headerActions;
  final Widget child;
  const ConnectivePageShell({
    super.key,
    required this.currentIndex,
    required this.title,
    required this.state,
    required this.onNavigate,
    required this.child,
    this.headerActions = const [],
  });

  @override
  Widget build(BuildContext context) {
    final content = Column(children: [
      ConnectiveHeader(
          title: title, state: state, leadingActions: headerActions),
      // Update sign on every tab (dashboard/routing/
      // settings/logs share this shell). The builder
      // returns zero-footprint when quiet, so this slot
      // costs nothing until an update is available —
      // including right after a manual "Check Now" on
      // the Settings tab.
      state.updateBannerBuilder?.call() ?? const SizedBox.shrink(),
      // Error banner on EVERY tab (bug47): previously
      // lastError was only rendered inside the dashboard,
      // so failures from routing/settings/logs were
      // invisible where they happened.
      if (state.errorText != null)
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: C.xs),
          color: context.palette.danger.withValues(alpha: 0.85),
          child: Row(
            children: [
              Icon(Icons.error_outline,
                  size: 16, color: context.palette.danger),
              const SizedBox(width: C.sm),
              Expanded(
                child: Text(
                  state.errorText!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: T.bodySm(color: context.palette.onAccent),
                ),
              ),
              TextButton(
                onPressed: state.onDismissError,
                child: const Text('Dismiss'),
              ),
            ],
          ),
        ),
      Expanded(child: child),
    ]);
    if (context.findAncestorWidgetOfExactType<DesktopFrame>() != null) {
      return content;
    }
    return DesktopFrame(
        currentIndex: currentIndex,
        state: state,
        onNavigate: onNavigate,
        child: content);
  }
}

/// Compact top status strip shared by all four pages.
class ConnectiveHeader extends StatelessWidget {
  final String title;
  final ConnectiveState state;
  final List<Widget> leadingActions;
  const ConnectiveHeader(
      {super.key,
      required this.title,
      required this.state,
      this.leadingActions = const []});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
      child: Row(
        children: [
          Text(localized(context, title),
              style: T.headlineLg(color: context.palette.textPrimary)),
          const SizedBox(width: 20),
          Expanded(
              child: ListenableBuilder(
                  listenable: state,
                  builder: (context, _) => Row(children: [
                        Icon(Icons.circle,
                            size: 7,
                            color: state.isConnected
                                ? context.palette.success
                                : context.palette.textTertiary),
                        const SizedBox(width: 7),
                        Flexible(
                            child: Text(
                                state.isConnected
                                    ? 'Protected · ${state.activeNode} · ${state.activeMs}'
                                    : '${state.isReconnecting ? context.l10n.statusReconnecting : 'Disconnected'} · ${state.activeNode}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: T.bodySm(
                                    color: context.palette.textSecondary))),
                      ]))),
          for (final w in leadingActions) ...[w, const SizedBox(width: C.sm)],
          TunPill(state: state),
        ],
      ),
    );
  }
}
