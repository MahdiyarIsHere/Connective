import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/connective_theme.dart';

// ---------------------------------------------------------------------------
// Shared design-system widgets (spec section 1).
//
// Every colour, corner radius and spacing value below comes from
// [ConnectiveTheme]. Fixed control dimensions (switch track, chip height, …)
// are named here rather than inlined so no bare "magic numbers" leak into the
// call sites.
// ---------------------------------------------------------------------------

const Duration _hoverDuration = ConnectiveMotion.hover;
const Duration _switchDuration = ConnectiveMotion.switchThumb;
const Duration _errorDuration = ConnectiveMotion.validation;

/// Keep the controllers alive until the dialog's exit transition has finished.
class DialogFields extends StatefulWidget {
  const DialogFields({super.key, required this.initial, required this.builder});
  final List<String> initial;
  final Widget Function(BuildContext, StateSetter, List<TextEditingController>)
      builder;

  @override
  State<DialogFields> createState() => _DialogFieldsState();
}

class _DialogFieldsState extends State<DialogFields> {
  late final fields = [
    for (final value in widget.initial) TextEditingController(text: value)
  ];

  @override
  void dispose() {
    for (final field in fields) {
      field.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, setState, fields);
}

const double _gap6 = 6;
const double _captionGap = 2;
const double _disabledOpacity = 0.45;

const double _rowIcon = ConnectiveTheme.iconSize;
const double _rowMinHeight = 44;
const double _rowMinHeightWithCaption = 48;

const double _switchTrackW = 36;
const double _switchTrackH = 20;
const double _switchThumb = 16;
const double _switchInset = 2;

const double _segmentHeight = 36;
const double _segmentInset = 2;
const double _segmentIcon = 16;

const double _chipHeight = 30;
const double _chipPadH = 12;

const double _statusChipHeight = 22;
const double _statusChipPadH = 8;
const double _statusDot = 6;

const double _buttonHeight = ConnectiveTheme.controlHeight;
const double _buttonPadH = 14;
const double _buttonIcon = 16;
const double _buttonSpinner = 14;
const double _spinnerStroke = 1.5;

const double _iconButtonIcon = ConnectiveTheme.iconSize;

const double _fieldHeight = ConnectiveTheme.controlHeight;
const double _fieldPadH = 12;
const double _fieldIcon = 16;
const double _focusBorderWidth = 1.5;

// No drawn-flag metrics: server names are shown verbatim (flag emoji
// included) and no separate flag asset is drawn next to them, so the
// flag appears exactly once — the one already in the stored name.

/// Renders a server name exactly as the daemon supplied it.
///
/// This is the ONE widget for every place a server name appears (list rows,
/// the connection card, sidebar, sticky bar, dialogs, notifications). It:
///
/// * never truncates and never strips anything — [softWrap] on, no line
///   cap, no ellipsis/fade/clip, and the full stored string (flag emoji,
///   ⭐, ♾️) is rendered verbatim;
/// * wraps each right-to-left run in Unicode directional isolates so
///   mixed Latin/Persian names keep their parentheses and word order;
/// * inherits the theme's fallback chain (Vazirmatn + Noto Color Emoji) so
///   Persian and the ⭐/♾️ markers draw at the same weight and size.
class ServerNameText extends StatelessWidget {
  final String text;
  final TextStyle? style;
  final TextAlign textAlign;

  const ServerNameText(
    this.text, {
    super.key,
    this.style,
    this.textAlign = TextAlign.start,
  });

  static const String _fsi = '\u2068'; // first-strong isolate
  static const String _pdi = '\u2069'; // pop directional isolate

  /// The exact string handed to [Text]. RTL runs (Persian/Arabic words,
  /// including the spaces between them) are wrapped in isolates; every
  /// other character — flag emoji and ⭐/♾️ markers included — is passed
  /// through untouched. Tests can use this to locate the rendered name.
  static String renderString(String raw) {
    // Drop VS16 (U+FE0F) after ⭐/♾️: it requests emoji presentation,
    // but the bundled Noto Color Emoji has no VS16 cmap entry, which
    // makes some engines (Windows) drop the whole cluster — the
    // markers rendered invisible. The bare codepoints are present
    // in the bundled font and draw correctly everywhere.
    final runes0 = raw.runes.toList();
    var hasVs16 = false;
    for (var i = 1; i < runes0.length; i++) {
      if (runes0[i] == 0xFE0F &&
          (runes0[i - 1] == 0x2B50 || runes0[i - 1] == 0x267E)) {
        hasVs16 = true;
        break;
      }
    }
    if (hasVs16) {
      final buf0 = StringBuffer();
      for (var i = 0; i < runes0.length; i++) {
        final r = runes0[i];
        if (r == 0xFE0F &&
            i > 0 &&
            (runes0[i - 1] == 0x2B50 || runes0[i - 1] == 0x267E)) {
          continue;
        }
        buf0.writeCharCode(r);
      }
      raw = buf0.toString();
    }
    if (!_containsRtl(raw)) return raw;
    final runes = raw.runes.toList();
    bool isRunRune(int i) {
      final r = runes[i];
      if (_isRtl(r)) return true;
      // A space between two RTL words belongs to the RTL run; a space
      // before LTR text ends it (so following parentheses stay LTR).
      if (r == 0x20) {
        for (var j = i + 1; j < runes.length; j++) {
          if (runes[j] == 0x20) continue;
          return _isRtl(runes[j]);
        }
      }
      if (r == 0x200C) return i > 0 && _isRtl(runes[i - 1]); // ZWNJ
      return false;
    }

    final out = StringBuffer();
    var inRtl = false;
    for (var i = 0; i < runes.length; i++) {
      final rtl = isRunRune(i);
      if (rtl && !inRtl) {
        out.write(_fsi);
        inRtl = true;
      } else if (!rtl && inRtl) {
        out.write(_pdi);
        inRtl = false;
      }
      out.writeCharCode(runes[i]);
    }
    if (inRtl) out.write(_pdi);
    return out.toString();
  }

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final effective = style ?? t.rowTitle;
    return Text(
      renderString(text),
      style: effective,
      // Emoji markers (⭐/♾️) have taller glyph boxes than the text
      // fonts; at the theme's 1.38 line height they clip top/bottom.
      // Force a taller strut so the line box always fits them.
      strutStyle: StrutStyle(
        fontSize: effective.fontSize ?? 13,
        height: 1.5,
        forceStrutHeight: true,
      ),
      textAlign: textAlign,
      softWrap: true,
      maxLines: null,
      overflow: TextOverflow.visible,
      // Names stay left-aligned even when they contain an RTL run; the
      // isolate above keeps the run's internal ordering correct.
      textDirection: TextDirection.ltr,
    );
  }

  static bool _containsRtl(String s) {
    for (final rune in s.runes) {
      if (_isRtl(rune)) return true;
    }
    return false;
  }

  static bool _isRtl(int rune) =>
      (rune >= 0x0590 && rune <= 0x08FF) ||
      (rune >= 0xFB1D && rune <= 0xFDFF) ||
      (rune >= 0xFE70 && rune <= 0xFEFF);
}

/// Shows a modal using the shared dialog choreography.
///
/// The route enters over 200ms (scrim 0 → target in the first 150ms, dialog
/// fade 0 → 1, scale 0.97 → 1, rise 8px) and leaves over an effective 120ms.
/// The installed Flutter SDK's `showGeneralDialog` has no
/// `reverseTransitionDuration` parameter, so the exit is compressed inside
/// the transition builder by reading the animation direction: the reverse
/// legend completes visually in [ConnectiveMotion.dialogExit] even though the
/// route itself is torn down on the 200ms reverse timeline.
Future<T?> showConnectiveDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
}) {
  final t = ConnectiveTheme.of(context);
  final reduce = ConnectiveMotion.reduced(context);
  final enterMs = ConnectiveMotion.dialogEnter.inMilliseconds;
  final scrimRatio = ConnectiveMotion.dialogScrim.inMilliseconds / enterMs;
  final exitRatio = enterMs / ConnectiveMotion.dialogExit.inMilliseconds;
  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    barrierLabel:
        Localizations.of<MaterialLocalizations>(context, MaterialLocalizations)
                ?.modalBarrierDismissLabel ??
            'Dismiss',
    barrierColor: ConnectiveTheme.transparent,
    transitionDuration: reduce ? Duration.zero : ConnectiveMotion.dialogEnter,
    pageBuilder: (dialogContext, _, __) => builder(dialogContext),
    transitionBuilder: (dialogContext, animation, _, child) {
      Widget scrim(double opacity) => Positioned.fill(
            child: IgnorePointer(
              child: ColoredBox(
                color: t.scrim.withValues(alpha: t.scrim.a * opacity),
              ),
            ),
          );

      if (reduce) {
        return Stack(
          children: [
            scrim(1),
            Positioned.fill(child: child),
          ],
        );
      }

      return AnimatedBuilder(
        animation: animation,
        child: child,
        builder: (context, child) {
          final reversing = animation.status == AnimationStatus.reverse;
          if (!reversing) {
            final shown =
                ConnectiveMotion.enter.transform(animation.value.clamp(0, 1));
            final scrimShown = ConnectiveMotion.standard
                .transform((animation.value / scrimRatio).clamp(0, 1));
            return Stack(
              children: [
                scrim(scrimShown),
                Positioned.fill(
                  child: Opacity(
                    opacity: shown,
                    child: Transform.translate(
                      offset: Offset(
                        0,
                        ConnectiveMotion.dialogSlide * (1 - shown),
                      ),
                      child: Transform.scale(
                        scale: ConnectiveMotion.dialogScale +
                            (1 - ConnectiveMotion.dialogScale) *
                                Curves.easeOutBack.transform(animation.value),
                        child: child,
                      ),
                    ),
                  ),
                ),
              ],
            );
          }

          // Reverse: the raw animation runs 1 → 0 over 200ms. Compress the
          // visible motion into the first 120ms, then hold hidden.
          final exitProgress =
              ((1 - animation.value) * exitRatio).clamp(0.0, 1.0);
          final hidden =
              ConnectiveMotion.exit.transform(exitProgress).clamp(0.0, 1.0);
          return Stack(
            children: [
              scrim(1 - hidden),
              Positioned.fill(
                child: Opacity(
                  opacity: 1 - hidden,
                  child: Transform.translate(
                    offset: Offset(
                      0,
                      ConnectiveMotion.dialogSlide * hidden,
                    ),
                    child: Transform.scale(
                      scale: 1 - (1 - ConnectiveMotion.dialogScale) * hidden,
                      child: child,
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      );
    },
  );
}

Widget _liftLabel(Widget child, Animation<double> animation) => FadeTransition(
      opacity: animation,
      child: SlideTransition(
        position: Tween(begin: const Offset(0, .22), end: Offset.zero)
            .animate(animation),
        child: child,
      ),
    );

/// Lift the incoming status into the old label's slot.
class CStatusSwap extends StatelessWidget {
  final Widget child;

  const CStatusSwap({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: ConnectiveMotion.dur(context, ConnectiveMotion.statusSwitch),
      switchInCurve: ConnectiveMotion.standard,
      switchOutCurve: ConnectiveMotion.standard,
      transitionBuilder: _liftLabel,
      child: child,
    );
  }
}

/// Expanding banner/panel entrance: AnimatedSize plus a fade. The child is
/// mounted immediately so the size transition has something to measure.
class CExpandIn extends StatefulWidget {
  final Widget child;

  const CExpandIn({super.key, required this.child});

  @override
  State<CExpandIn> createState() => _CExpandInState();
}

class _CExpandInState extends State<CExpandIn> {
  bool _open = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _open = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final reduce = ConnectiveMotion.reduced(context);
    return AnimatedSize(
      duration: reduce ? Duration.zero : ConnectiveMotion.bannerExpand,
      curve: ConnectiveMotion.standard,
      alignment: Alignment.topCenter,
      clipBehavior: Clip.hardEdge,
      child: AnimatedOpacity(
        opacity: _open ? 1 : 0,
        duration: reduce ? Duration.zero : ConnectiveMotion.bannerFade,
        curve: ConnectiveMotion.standard,
        child: _open ? widget.child : const SizedBox.shrink(),
      ),
    );
  }
}

/// Paints the shared keyboard-focus ring around [child] while [focused].
///
/// The ring is drawn outside the child (offset 2) with a transparent centre,
/// so it never changes the control's layout or hit box.
class CFocusFrame extends StatelessWidget {
  final Widget child;
  final bool focused;
  final double radius;

  const CFocusFrame({
    super.key,
    required this.child,
    required this.focused,
    required this.radius,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    const offset = ConnectiveTheme.focusRingOffset;
    // Keep the Stack in the tree at all times so gaining or losing focus
    // never re-parents (and therefore never rebuilds) the wrapped control —
    // that would drop a text field's editing state mid-keystroke.
    return Stack(
      clipBehavior: Clip.none,
      children: [
        child,
        Positioned(
          left: -offset,
          top: -offset,
          right: -offset,
          bottom: -offset,
          child: IgnorePointer(
            child: AnimatedOpacity(
              opacity: focused ? 1 : 0,
              duration: ConnectiveMotion.dur(
                context,
                ConnectiveMotion.focusRing,
              ),
              curve: ConnectiveMotion.standard,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(radius + offset),
                  border: Border.all(
                    color: t.focusRing,
                    width: ConnectiveTheme.focusRingWidth,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Adds keyboard focus and the shared focus ring to a custom control.
///
/// Enter, Space and the numpad Enter activate [onActivate]. Pointer-down
/// also requests focus, matching native desktop widgets. Disabled controls
/// are skipped by the traversal order and never paint the ring.
class CFocusRing extends StatefulWidget {
  final Widget child;
  final bool enabled;
  final VoidCallback? onActivate;
  final double radius;
  final FocusNode? focusNode;

  const CFocusRing({
    super.key,
    required this.child,
    required this.radius,
    this.enabled = true,
    this.onActivate,
    this.focusNode,
  });

  @override
  State<CFocusRing> createState() => _CFocusRingState();
}

class _CFocusRingState extends State<CFocusRing> {
  FocusNode? _owned;
  bool _focused = false;

  FocusNode get _node => widget.focusNode ?? (_owned ??= FocusNode());

  @override
  void didUpdateWidget(covariant CFocusRing oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode && _owned != null) {
      _owned!.dispose();
      _owned = null;
      _focused = false;
    }
  }

  @override
  void dispose() {
    _owned?.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!widget.enabled || widget.onActivate == null) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter ||
            event.logicalKey == LogicalKeyboardKey.space)) {
      widget.onActivate!();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.enabled;
    return Focus(
      focusNode: _node,
      canRequestFocus: enabled,
      skipTraversal: !enabled,
      onFocusChange: (value) {
        if (_focused != value) setState(() => _focused = value);
      },
      onKeyEvent: _onKey,
      child: Listener(
        onPointerDown: enabled ? (_) => _node.requestFocus() : null,
        child: CFocusFrame(
          focused: _focused && enabled,
          radius: widget.radius,
          child: widget.child,
        ),
      ),
    );
  }
}

/// Draws the shared keyboard-focus ring around a control that manages its
/// own focus (a [TextField], a popup-menu trigger, ...).
///
/// The wrapper never takes focus itself — it only mirrors whether any
/// descendant is focused — so it adds no extra tab stop and leaves the
/// control's activation behaviour untouched.
class CFocusRingScope extends StatefulWidget {
  final Widget child;
  final double radius;
  final bool enabled;

  const CFocusRingScope({
    super.key,
    required this.child,
    required this.radius,
    this.enabled = true,
  });

  @override
  State<CFocusRingScope> createState() => _CFocusRingScopeState();
}

class _CFocusRingScopeState extends State<CFocusRingScope> {
  late final FocusNode _node;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _node = FocusNode(skipTraversal: true);
  }

  @override
  void dispose() {
    _node.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: _node,
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (value) {
        if (_focused != value) setState(() => _focused = value);
      },
      child: CFocusFrame(
        focused: widget.enabled && _focused,
        radius: widget.radius,
        child: widget.child,
      ),
    );
  }
}

/// Group card: a single surface with a hairline border and rows separated by
/// inset hairlines. Never nest a second card inside it.
class CGroup extends StatelessWidget {
  final List<Widget> children;

  const CGroup({super.key, required this.children});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) {
        rows.add(
          Padding(
            padding:
                const EdgeInsets.symmetric(horizontal: ConnectiveTheme.s16),
            child: Container(
              height: ConnectiveTheme.borderWidth,
              color: t.divider,
            ),
          ),
        );
      }
      rows.add(children[i]);
    }
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(ConnectiveTheme.radiusCard),
        border: Border.all(
          color: t.border,
          width: ConnectiveTheme.borderWidth,
        ),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: rows),
    );
  }
}

/// One row inside a [CGroup]: optional 18px icon, a title with an optional
/// caption, and an optional trailing control. Hover is a flat surface change,
/// never a lift or shadow.
class CRow extends StatefulWidget {
  final IconData? icon;
  final String title;
  final String? caption;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;
  final bool enabled;

  const CRow({
    super.key,
    this.icon,
    required this.title,
    this.caption,
    this.trailing,
    this.onTap,
    this.selected = false,
    this.enabled = true,
  });

  @override
  State<CRow> createState() => _CRowState();
}

class _CRowState extends State<CRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final active = widget.enabled;
    final showHover = active && _hover && !widget.selected;
    final background = widget.selected
        ? t.accentTint
        : showHover
            ? t.surfaceHover
            : ConnectiveTheme.transparent;
    final iconColor = widget.selected ? t.accent : t.textSecondary;

    final content = Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: ConnectiveTheme.s16,
        vertical: ConnectiveTheme.s12,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (widget.icon != null) ...[
            Icon(widget.icon, size: _rowIcon, color: iconColor),
            const SizedBox(width: ConnectiveTheme.s12),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(widget.title, style: t.rowTitle),
                if (widget.caption != null) ...[
                  const SizedBox(height: _captionGap),
                  Text(widget.caption!, style: t.caption),
                ],
              ],
            ),
          ),
          if (widget.trailing != null) ...[
            const SizedBox(width: ConnectiveTheme.s12),
            widget.trailing!,
          ],
        ],
      ),
    );

    return CFocusRing(
      radius: ConnectiveTheme.rMd,
      enabled: active && widget.onTap != null,
      onActivate: active ? widget.onTap : null,
      child: Semantics(
        button: widget.onTap != null,
        selected: widget.selected,
        enabled: active,
        child: Opacity(
          opacity: active ? 1 : _disabledOpacity,
          child: MouseRegion(
            cursor: widget.onTap != null && active
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onEnter: active ? (_) => setState(() => _hover = true) : null,
            onExit: active ? (_) => setState(() => _hover = false) : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: active ? widget.onTap : null,
              child: AnimatedContainer(
                duration:
                    ConnectiveMotion.dur(context, ConnectiveMotion.selection),
                curve: ConnectiveMotion.standard,
                constraints: BoxConstraints(
                  minHeight: widget.caption == null
                      ? _rowMinHeight
                      : _rowMinHeightWithCaption,
                ),
                // Selected: inset (4px from the card edge) accentTint
                // box with a 1px accent border and 10px radius.
                // Unselected: plain surface, full-width hover only.
                margin: widget.selected
                    ? const EdgeInsets.all(ConnectiveTheme.s4)
                    : EdgeInsets.zero,
                decoration: BoxDecoration(
                  color: background,
                  borderRadius: widget.selected
                      ? BorderRadius.circular(ConnectiveTheme.rMd)
                      : BorderRadius.zero,
                  border: Border.all(
                    color: widget.selected
                        ? t.accentBorder
                        : ConnectiveTheme.transparent,
                    width: ConnectiveTheme.borderWidth,
                  ),
                ),
                child: content,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Compact switch: 36×20 track, 16px surface thumb with a 2px inset.
class CSwitch extends StatelessWidget {
  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool enabled;

  const CSwitch({
    super.key,
    required this.value,
    this.onChanged,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final active = enabled && onChanged != null;
    final duration = ConnectiveMotion.dur(context, _switchDuration);
    return CFocusRing(
      radius: ConnectiveTheme.rPill,
      enabled: active,
      onActivate: active ? () => onChanged!(!value) : null,
      child: Semantics(
        toggled: value,
        enabled: active,
        child: Opacity(
          opacity: active ? 1 : _disabledOpacity,
          child: MouseRegion(
            cursor:
                active ? SystemMouseCursors.click : SystemMouseCursors.basic,
            child: GestureDetector(
              onTap: active ? () => onChanged!(!value) : null,
              child: AnimatedContainer(
                duration: duration,
                curve: ConnectiveMotion.standard,
                width: _switchTrackW,
                height: _switchTrackH,
                decoration: BoxDecoration(
                  color: value ? t.accent : t.switchOff,
                  borderRadius: BorderRadius.circular(ConnectiveTheme.rPill),
                  border: Border.all(
                    color: value ? t.accent : t.border,
                    width: ConnectiveTheme.borderWidth,
                  ),
                ),
                child: AnimatedAlign(
                  duration: duration,
                  curve: ConnectiveMotion.standard,
                  alignment:
                      value ? Alignment.centerRight : Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.all(_switchInset),
                    child: Container(
                      width: _switchThumb,
                      height: _switchThumb,
                      decoration: BoxDecoration(
                        // Light thumb on the accent track; surface
                        // knob when off (dark surface on dark track
                        // would be invisible, so off uses the knob
                        // token which only differs on the accent).
                        color: value ? t.onAccent : t.switchKnob,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Segmented control; the thumb slides 150ms easeOutCubic (no spring).
class CSegmentedItem<T> {
  final T value;
  final String label;
  final IconData? icon;

  const CSegmentedItem({
    required this.value,
    required this.label,
    this.icon,
  });
}

class CSegmented<T> extends StatefulWidget {
  final List<CSegmentedItem<T>> items;
  final T value;
  final ValueChanged<T> onChanged;

  const CSegmented({
    super.key,
    required this.items,
    required this.value,
    required this.onChanged,
  });

  @override
  State<CSegmented<T>> createState() => _CSegmentedState<T>();
}

class _CSegmentedState<T> extends State<CSegmented<T>>
    with SingleTickerProviderStateMixin {
  late final AnimationController _thumb;

  int get _targetIndex {
    final i = widget.items.indexWhere((item) => item.value == widget.value);
    return i < 0 ? 0 : i;
  }

  @override
  void initState() {
    super.initState();
    _thumb = AnimationController(
      vsync: this,
      duration: ConnectiveMotion.selection,
      value: _targetIndex.toDouble(),
    );
  }

  @override
  void didUpdateWidget(covariant CSegmented<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value ||
        oldWidget.items.length != widget.items.length) {
      _goTo(_targetIndex.toDouble());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.maybeOf(context)?.disableAnimations ?? false) {
      _thumb.value = _targetIndex.toDouble();
    }
  }

  /// Slides the thumb over 150ms easeOutCubic — no spring, no bounce.
  void _goTo(double target) {
    final reduce = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (reduce || (_thumb.value - target).abs() < 0.001) {
      _thumb.value = target;
      return;
    }
    _thumb.animateTo(
      target,
      duration: ConnectiveMotion.dur(context, ConnectiveMotion.selection),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void dispose() {
    _thumb.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final count = widget.items.length;
    return LayoutBuilder(
      builder: (context, box) {
        final innerWidth = math.max(0, box.maxWidth - _segmentInset * 2);
        final segmentWidth = count == 0 ? 0.0 : innerWidth / count;
        return Container(
          height: _segmentHeight,
          padding: const EdgeInsets.all(_segmentInset),
          decoration: BoxDecoration(
            color: t.neutralChip,
            borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
          ),
          child: count == 0
              ? const SizedBox.shrink()
              : AnimatedBuilder(
                  animation: _thumb,
                  builder: (context, _) {
                    final position =
                        _thumb.value.clamp(0.0, (count - 1).toDouble());
                    return Stack(
                      children: [
                        Positioned(
                          left: position * segmentWidth,
                          top: ConnectiveTheme.s0,
                          bottom: ConnectiveTheme.s0,
                          width: segmentWidth,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: t.surface,
                              borderRadius: BorderRadius.circular(
                                ConnectiveTheme.rFocus,
                              ),
                              border: Border.all(
                                color: t.border,
                                width: ConnectiveTheme.borderWidth,
                              ),
                            ),
                          ),
                        ),
                        Row(
                          children: [
                            for (var i = 0; i < count; i++)
                              Expanded(child: _segment(context, t, i)),
                          ],
                        ),
                      ],
                    );
                  },
                ),
        );
      },
    );
  }

  Widget _segment(BuildContext context, ConnectiveTheme t, int index) {
    final item = widget.items[index];
    final selected = item.value == widget.value;
    final color = selected ? t.accent : t.textSecondary;
    return CFocusRing(
      radius: ConnectiveTheme.rFocus,
      onActivate: () => widget.onChanged(item.value),
      child: Semantics(
        button: true,
        selected: selected,
        inMutuallyExclusiveGroup: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => widget.onChanged(item.value),
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (item.icon != null) ...[
                    Icon(item.icon, size: _segmentIcon, color: color),
                    const SizedBox(width: _gap6),
                  ],
                  AnimatedDefaultTextStyle(
                    duration:
                        ConnectiveMotion.dur(context, ConnectiveMotion.fast),
                    curve: ConnectiveMotion.standard,
                    style: t.buttonText.copyWith(color: color),
                    child: Text(item.label),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Flat filter chip.
class CChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget? leading;

  const CChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.leading,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return CFocusRing(
      radius: ConnectiveTheme.rPill,
      onActivate: onTap,
      child: Semantics(
        button: true,
        selected: selected,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: AnimatedContainer(
              duration: ConnectiveMotion.dur(context, ConnectiveMotion.fast),
              curve: ConnectiveMotion.standard,
              height: _chipHeight,
              padding: const EdgeInsets.symmetric(horizontal: _chipPadH),
              decoration: BoxDecoration(
                color: selected ? t.accentTint : ConnectiveTheme.transparent,
                borderRadius: BorderRadius.circular(ConnectiveTheme.rPill),
                border: Border.all(
                  color: selected ? ConnectiveTheme.transparent : t.border,
                  width: ConnectiveTheme.borderWidth,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (leading != null) ...[
                    leading!,
                    const SizedBox(width: _gap6),
                  ],
                  Text(
                    label,
                    style: t.caption.copyWith(
                      fontWeight: FontWeight.w500,
                      color: selected ? t.accent : t.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Small status pill (success, warning, danger, neutral).
enum CStatusTone { success, warning, danger, neutral }

class CStatusChip extends StatelessWidget {
  final String label;
  final CStatusTone tone;
  final bool dot;

  const CStatusChip({
    super.key,
    required this.label,
    required this.tone,
    this.dot = true,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final Color background;
    final Color foreground;
    switch (tone) {
      case CStatusTone.success:
        background = t.successTint;
        foreground = t.success;
        break;
      case CStatusTone.warning:
        background = t.warningTint;
        foreground = t.warning;
        break;
      case CStatusTone.danger:
        background = t.dangerTint;
        foreground = t.danger;
        break;
      case CStatusTone.neutral:
        background = t.neutralChip;
        foreground = t.textSecondary;
        break;
    }
    return AnimatedContainer(
      duration: ConnectiveMotion.dur(context, ConnectiveMotion.chipColor),
      curve: ConnectiveMotion.standard,
      height: _statusChipHeight,
      padding: const EdgeInsets.symmetric(horizontal: _statusChipPadH),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(ConnectiveTheme.rPill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dot) ...[
            Container(
              width: _statusDot,
              height: _statusDot,
              decoration: BoxDecoration(
                color: foreground,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: _gap6),
          ],
          Text(
            label,
            style: t.chipText.copyWith(color: foreground),
          ),
        ],
      ),
    );
  }
}

/// Button with primary, secondary and text variants. Flat by design: no
/// elevation, no splash, hover and pressed are colour changes only.
enum CButtonVariant { primary, secondary, text }

class CButton extends StatefulWidget {
  final String label;
  final VoidCallback? onPressed;
  final CButtonVariant variant;
  final IconData? icon;
  final bool loading;

  const CButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.variant = CButtonVariant.secondary,
    this.icon,
    this.loading = false,
  });

  @override
  State<CButton> createState() => _CButtonState();
}

class _CButtonState extends State<CButton> {
  bool _hover = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final interactive = widget.onPressed != null && !widget.loading;

    final Color background;
    final Color foreground;
    final Color borderColor;
    switch (widget.variant) {
      case CButtonVariant.primary:
        background =
            _pressed ? t.accentPressed : (_hover ? t.accentHover : t.accent);
        foreground = t.onAccent;
        borderColor = ConnectiveTheme.transparent;
        break;
      case CButtonVariant.secondary:
        background =
            _pressed ? t.surfacePressed : (_hover ? t.surfaceHover : t.surface);
        foreground = t.textPrimary;
        borderColor = t.border;
        break;
      case CButtonVariant.text:
        background = ConnectiveTheme.transparent;
        foreground =
            _pressed ? t.accentPressed : (_hover ? t.accentHover : t.accent);
        borderColor = ConnectiveTheme.transparent;
        break;
    }

    final label = Row(
      key: const ValueKey('label'),
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.icon != null) ...[
          Icon(widget.icon, size: _buttonIcon, color: foreground),
          const SizedBox(width: ConnectiveTheme.s8),
        ],
        Text(
          widget.label,
          style: t.buttonText.copyWith(color: foreground),
        ),
      ],
    );

    final spinner = SizedBox(
      key: const ValueKey('loading'),
      width: _buttonSpinner,
      height: _buttonSpinner,
      child: CircularProgressIndicator(
        strokeWidth: _spinnerStroke,
        color: foreground,
      ),
    );

    return CFocusRing(
      radius: ConnectiveTheme.rMd,
      enabled: interactive,
      onActivate: interactive ? widget.onPressed : null,
      child: Semantics(
        button: true,
        enabled: widget.onPressed != null,
        label: widget.label,
        child: Opacity(
          opacity: widget.onPressed == null ? _disabledOpacity : 1,
          child: MouseRegion(
            cursor: interactive
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onEnter: interactive ? (_) => setState(() => _hover = true) : null,
            onExit: interactive ? (_) => setState(() => _hover = false) : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: interactive ? widget.onPressed : null,
              onTapDown:
                  interactive ? (_) => setState(() => _pressed = true) : null,
              onTapUp:
                  interactive ? (_) => setState(() => _pressed = false) : null,
              onTapCancel:
                  interactive ? () => setState(() => _pressed = false) : null,
              child: AnimatedContainer(
                duration: ConnectiveMotion.dur(context, _hoverDuration),
                curve: ConnectiveMotion.standard,
                height: _buttonHeight,
                transformAlignment: Alignment.center,
                transform: Matrix4.diagonal3Values(
                    interactive && _pressed ? .97 : 1,
                    interactive && _pressed ? .95 : 1,
                    1),
                padding: const EdgeInsets.symmetric(horizontal: _buttonPadH),
                decoration: BoxDecoration(
                  color: background,
                  borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
                  border: Border.all(
                    color: borderColor,
                    width: ConnectiveTheme.borderWidth,
                  ),
                ),
                child: AnimatedSwitcher(
                  duration:
                      ConnectiveMotion.dur(context, ConnectiveMotion.fast),
                  transitionBuilder: _liftLabel,
                  child: widget.loading ? spinner : label,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Square icon button, at least 32×32, flat hover. Three treatments:
/// plain (transparent), [ghost] (hairline border, no fill — the toolbar
/// standard), and [tinted] (accent-filled — reserved for the single
/// primary "+" action). Always pass a [tooltip] for icon-only buttons.
class CIconButton extends StatefulWidget {
  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final bool tinted;
  final bool ghost;
  final Color? iconColor;
  final double size;

  const CIconButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.tinted = false,
    this.ghost = false,
    this.iconColor,
    this.size = 32,
  });

  @override
  State<CIconButton> createState() => _CIconButtonState();
}

class _CIconButtonState extends State<CIconButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final enabled = widget.onPressed != null;
    final effectiveSize = widget.size < 32 ? 32.0 : widget.size;
    final accentFilled = widget.tinted && !widget.ghost;
    final color = widget.iconColor ??
        (accentFilled
            ? t.onAccent
            : (_hover && enabled ? t.textPrimary : t.textSecondary));
    final background = accentFilled
        ? (_hover && enabled ? t.accentHover : t.accent)
        : (_hover && enabled ? t.surfaceHover : ConnectiveTheme.transparent);
    final borderColor = widget.ghost ? t.border : ConnectiveTheme.transparent;

    final button = CFocusRing(
      radius: ConnectiveTheme.rMd,
      enabled: enabled,
      onActivate: enabled ? widget.onPressed : null,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: widget.tooltip,
        child: Opacity(
          opacity: enabled ? 1 : _disabledOpacity,
          child: MouseRegion(
            cursor:
                enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
            onEnter: enabled ? (_) => setState(() => _hover = true) : null,
            onExit: enabled ? (_) => setState(() => _hover = false) : null,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: enabled ? widget.onPressed : null,
              child: AnimatedContainer(
                duration: ConnectiveMotion.dur(context, _hoverDuration),
                curve: ConnectiveMotion.standard,
                width: effectiveSize,
                height: effectiveSize,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: background,
                  borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
                  border: Border.all(
                    color: borderColor,
                    width: ConnectiveTheme.borderWidth,
                  ),
                ),
                child: AnimatedScale(
                  scale: enabled && _hover ? 1.1 : 1,
                  duration:
                      ConnectiveMotion.dur(context, ConnectiveMotion.fast),
                  curve: Curves.easeOutBack,
                  child: Icon(
                    widget.icon,
                    size: _iconButtonIcon,
                    color: color,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    if (widget.tooltip == null) return button;
    return Tooltip(message: widget.tooltip!, child: button);
  }
}

/// The one page scaffold used by every desktop page (Dashboard, Routing,
/// Settings, Logs): a centred column, max width 840, 24px horizontal and
/// top padding, page title at the top-left of the column. Pages supply
/// their scrollable/flexible body as [child]; horizontal framing lives
/// only here. [showTitle] exists for the Android embedding of Logs,
/// where the app bar already carries the title.
class CPageScaffold extends StatelessWidget {
  final String title;
  final Widget child;
  final bool showTitle;

  const CPageScaffold({
    super.key,
    required this.title,
    required this.child,
    this.showTitle = true,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ConnectiveTheme.pagePadH,
        ConnectiveTheme.pagePadTop,
        ConnectiveTheme.pagePadH,
        0,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints:
              const BoxConstraints(maxWidth: ConnectiveTheme.contentMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (showTitle) ...[
                Text(title, style: t.pageTitle),
                const SizedBox(height: ConnectiveTheme.s16),
              ],
              Expanded(child: child),
            ],
          ),
        ),
      ),
    );
  }
}

/// Small round status dot (8px by default). Colour cross-fades over
/// 150ms. With [pulse] it breathes at 2s opacity — used ONLY for the
/// transient "Connecting" state, never in steady states, and never when
/// the platform requests reduced motion.
class CStatusDot extends StatefulWidget {
  final Color color;
  final double size;
  final bool pulse;
  final String? label;

  const CStatusDot({
    super.key,
    required this.color,
    this.size = ConnectiveTheme.statusDotSize,
    this.pulse = false,
    this.label,
  });

  @override
  State<CStatusDot> createState() => _CStatusDotState();
}

class _CStatusDotState extends State<CStatusDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;
  late final Animation<double> _pulseCurve;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: ConnectiveMotion.logPulse,
    );
    _pulseCurve = CurvedAnimation(
      parent: _pulse,
      curve: ConnectiveMotion.logPulseCurve,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  @override
  void didUpdateWidget(covariant CStatusDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pulse != widget.pulse) _syncPulse();
  }

  void _syncPulse() {
    final reduce = MediaQuery.maybeOf(context)?.disableAnimations ?? false;
    if (widget.pulse && !reduce) {
      if (!_pulse.isAnimating) _pulse.repeat(reverse: true);
    } else if (_pulse.isAnimating) {
      _pulse.stop();
      _pulse.value = 1;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dot = AnimatedContainer(
      duration: ConnectiveMotion.dur(context, ConnectiveMotion.selection),
      curve: ConnectiveMotion.standard,
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        color: widget.color,
        shape: BoxShape.circle,
      ),
    );
    final pulsing = widget.pulse &&
        !(MediaQuery.maybeOf(context)?.disableAnimations ?? false);
    final child = pulsing
        ? AnimatedBuilder(
            animation: _pulseCurve,
            builder: (context, child) => Opacity(
              opacity: 0.45 + 0.55 * _pulseCurve.value,
              child: child,
            ),
            child: dot,
          )
        : dot;
    if (widget.label == null) return child;
    return Semantics(label: widget.label, child: child);
  }
}

/// The one compact field for numeric settings (MTU, ports, intervals…)
/// and mono path fields: 36 high, hairline border, 10px radius, optional
/// unit suffix inside the field on the right in textTertiary. Callers
/// size it (numeric fields are fixed at [ConnectiveTheme.numericFieldWidth]).
class CCompactField extends StatelessWidget {
  final String initialValue;
  final String? suffixText;
  final TextAlign textAlign;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onSubmitted;
  final bool mono;
  final bool readOnly;
  final bool enabled;
  final VoidCallback? onTap;
  final Key? fieldKey;

  const CCompactField({
    super.key,
    required this.initialValue,
    this.suffixText,
    this.textAlign = TextAlign.start,
    this.keyboardType,
    this.onSubmitted,
    this.mono = false,
    this.readOnly = false,
    this.enabled = true,
    this.onTap,
    this.fieldKey,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return SizedBox(
      height: ConnectiveTheme.s36,
      child: CFocusRingScope(
        radius: ConnectiveTheme.rMd,
        child: TextFormField(
          key: fieldKey ?? ValueKey(initialValue),
          initialValue: initialValue,
          keyboardType: keyboardType,
          textAlign: textAlign,
          readOnly: readOnly,
          enabled: enabled,
          onTap: onTap,
          cursorColor: t.accent,
          style: mono ? t.logText : t.body.copyWith(color: t.textPrimary),
          decoration: InputDecoration(
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: ConnectiveTheme.s12,
              vertical: ConnectiveTheme.s9,
            ),
            constraints: const BoxConstraints(
              minHeight: ConnectiveTheme.s36,
              maxHeight: ConnectiveTheme.s36,
            ),
            suffixText: suffixText,
            suffixStyle: t.caption.copyWith(color: t.textTertiary),
          ),
          onFieldSubmitted: onSubmitted,
        ),
      ),
    );
  }
}

/// Labelled text field with focus, error and suffix support.
class CField extends StatefulWidget {
  final String? label;

  /// Optional label associated with the inner editable itself. It is not
  /// painted (the visible label lives above the field); kept for semantics
  /// and automation compatibility with the pre-redesign dialog fields.
  final String? inputLabel;
  final TextEditingController controller;
  final String? hint;
  final IconData? leadingIcon;
  final String? suffixText;
  final String? errorText;
  final bool enabled;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final int? maxLines;
  final TextAlign textAlign;
  final double? width;

  const CField({
    super.key,
    this.label,
    this.inputLabel,
    required this.controller,
    this.hint,
    this.leadingIcon,
    this.suffixText,
    this.errorText,
    this.enabled = true,
    this.keyboardType,
    this.onChanged,
    this.onSubmitted,
    this.maxLines = 1,
    this.textAlign = TextAlign.start,
    this.width,
  });

  @override
  State<CField> createState() => _CFieldState();
}

class _CFieldState extends State<CField> {
  late final FocusNode _focusNode;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode()..addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    if (!mounted) return;
    if (_focused != _focusNode.hasFocus) {
      setState(() => _focused = _focusNode.hasFocus);
    }
  }

  @override
  void dispose() {
    _focusNode
      ..removeListener(_onFocusChanged)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final hasError = widget.errorText != null;
    final borderColor = hasError ? t.danger : (_focused ? t.accent : t.border);
    final borderWidth = _focused ? _focusBorderWidth : 1.0;

    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.label != null) ...[
          Text(
            widget.label!,
            style: t.caption.copyWith(
              fontWeight: FontWeight.w500,
              color: t.textSecondary,
            ),
          ),
          const SizedBox(height: _gap6),
        ],
        CFocusFrame(
          focused: _focused && widget.enabled,
          radius: ConnectiveTheme.rMd,
          child: AnimatedContainer(
            duration: ConnectiveMotion.dur(context, ConnectiveMotion.fast),
            curve: ConnectiveMotion.standard,
            alignment: Alignment.centerLeft,
            constraints: const BoxConstraints(minHeight: _fieldHeight),
            padding: const EdgeInsets.symmetric(horizontal: _fieldPadH),
            decoration: BoxDecoration(
              color: t.surface,
              borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
              border: Border.all(color: borderColor, width: borderWidth),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (widget.leadingIcon != null) ...[
                  Icon(
                    widget.leadingIcon,
                    size: _fieldIcon,
                    color: t.textTertiary,
                  ),
                  const SizedBox(width: ConnectiveTheme.s8),
                ],
                Expanded(
                  child: TextField(
                    controller: widget.controller,
                    focusNode: _focusNode,
                    enabled: widget.enabled,
                    keyboardType: widget.keyboardType,
                    onChanged: widget.onChanged,
                    onSubmitted: widget.onSubmitted,
                    maxLines: widget.maxLines,
                    textAlign: widget.textAlign,
                    cursorColor: t.accent,
                    style: t.body.copyWith(color: t.textPrimary),
                    decoration: InputDecoration(
                      isCollapsed: true,
                      border: InputBorder.none,
                      hintText: widget.hint,
                      hintStyle: t.body.copyWith(color: t.textTertiary),
                      labelText: widget.inputLabel,
                      floatingLabelBehavior: FloatingLabelBehavior.never,
                      labelStyle: const TextStyle(
                        fontSize: ConnectiveTheme.fs0,
                        height: ConnectiveTheme.s0,
                        color: ConnectiveTheme.transparent,
                      ),
                    ),
                  ),
                ),
                if (widget.suffixText != null) ...[
                  const SizedBox(width: ConnectiveTheme.s8),
                  Text(
                    widget.suffixText!,
                    style: t.caption.copyWith(color: t.textTertiary),
                  ),
                ],
              ],
            ),
          ),
        ),
        AnimatedSize(
          duration: ConnectiveMotion.dur(context, _errorDuration),
          curve: ConnectiveMotion.standard,
          alignment: Alignment.topLeft,
          child: AnimatedSwitcher(
            duration: ConnectiveMotion.dur(context, _errorDuration),
            child: hasError
                ? Padding(
                    key: const ValueKey('error'),
                    padding: const EdgeInsets.only(top: ConnectiveTheme.s4),
                    child: Text(
                      widget.errorText!,
                      style: t.caption.copyWith(color: t.danger),
                    ),
                  )
                : const SizedBox.shrink(key: ValueKey('no-error')),
          ),
        ),
      ],
    );

    final field = Opacity(
      opacity: widget.enabled ? 1 : _disabledOpacity,
      child: column,
    );
    if (widget.width == null) return field;
    return SizedBox(width: widget.width, child: field);
  }
}

/// Compact status tag: warm pill with a tiny semantic light.
class StatusBadge extends StatelessWidget {
  final String label;
  final Color color;

  const StatusBadge({super.key, required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: ConnectiveTheme.s10,
        vertical: ConnectiveTheme.s4,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(ConnectiveTheme.rPill),
        border: Border.all(color: color.withValues(alpha: 0.24)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: ConnectiveTheme.rCheck,
            height: ConnectiveTheme.rCheck,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: ConnectiveTheme.s6),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: ConnectiveTheme.fs11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

/// Section header: a tiny amber rule, an uppercase label, optional
/// supporting count and action. Quiet, but unmistakably deliberate.
class SectionHeader extends StatelessWidget {
  final String title;
  final Widget? action;
  final String? count;
  final IconData? icon;

  const SectionHeader({
    super.key,
    required this.title,
    this.action,
    this.count,
    this.icon,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(
        top: ConnectiveTheme.s18,
        bottom: ConnectiveTheme.s8,
      ),
      child: Row(
        children: [
          if (icon != null) ...[
            Icon(icon, size: ConnectiveTheme.s14, color: t.textTertiary),
            const SizedBox(width: ConnectiveTheme.s8),
          ] else ...[
            Container(
              width: ConnectiveTheme.s12,
              height: ConnectiveTheme.borderWidth,
              color: t.border,
            ),
            const SizedBox(width: ConnectiveTheme.s8),
          ],
          Text(title, style: t.sectionLabel),
          if (count != null) ...[
            const SizedBox(width: ConnectiveTheme.s8),
            Text(
              count!,
              style: t.caption.copyWith(color: t.textTertiary),
            ),
          ],
          const Spacer(),
          if (action != null) action!,
        ],
      ),
    );
  }
}

/// Direction-B sentence-case section label (caption 12 / w600 / secondary).
class CSectionLabel extends StatelessWidget {
  final String label;
  final Widget? trailing;

  const CSectionLabel({super.key, required this.label, this.trailing});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(
        top: ConnectiveTheme.s16,
        bottom: ConnectiveTheme.s8,
      ),
      child: Row(
        children: [
          Expanded(child: Text(label, style: t.sectionLabel)),
          if (trailing != null) trailing!,
        ],
      ),
    );
  }
}

/// The one tag: caption 12 on a surfaceMuted wash, secondary text,
/// 4/8 padding and the button radius.
class CTag extends StatelessWidget {
  final String label;
  final Color? dotColor;
  final Color? textColor;

  const CTag({super.key, required this.label, this.dotColor, this.textColor});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: ConnectiveTheme.s8,
        vertical: ConnectiveTheme.s4,
      ),
      decoration: BoxDecoration(
        color: t.surfaceMuted,
        borderRadius: BorderRadius.circular(ConnectiveTheme.radiusButton),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dotColor != null) ...[
            Container(
              width: ConnectiveTheme.dotSize,
              height: ConnectiveTheme.dotSize,
              decoration:
                  BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: ConnectiveTheme.s4),
          ],
          Text(label, style: t.tagText.copyWith(color: textColor)),
        ],
      ),
    );
  }
}

/// One-border search/filter field shared by Servers and Logs.
///
/// This is deliberately a bare [TextField] with an [InputDecoration]
/// rather than a container wrapping another container: the spec calls for a
/// single 1 px hairline border that turns accent on focus, the button radius
/// and a 40 px height, with nothing nested or overflowing.
class CSearchField extends StatelessWidget {
  final TextEditingController controller;
  final String hint;
  final IconData prefixIcon;
  final ValueChanged<String>? onChanged;
  final TextInputAction? textInputAction;

  const CSearchField({
    super.key,
    required this.controller,
    required this.hint,
    required this.prefixIcon,
    this.onChanged,
    this.textInputAction,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final radius = BorderRadius.circular(ConnectiveTheme.radiusButton);
    OutlineInputBorder outline(Color color) => OutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(
            color: color,
            width: ConnectiveTheme.borderWidth,
          ),
        );

    return SizedBox(
      height: ConnectiveTheme.controlHeight,
      child: TextField(
        controller: controller,
        onChanged: onChanged,
        textInputAction: textInputAction,
        textAlignVertical: TextAlignVertical.center,
        style: t.body,
        decoration: InputDecoration(
          isDense: true,
          filled: true,
          fillColor: t.surface,
          hintText: hint,
          hintStyle: t.body.copyWith(color: t.textTertiary),
          prefixIcon: Icon(
            prefixIcon,
            size: ConnectiveTheme.iconSize,
            color: t.textSecondary,
          ),
          prefixIconConstraints: const BoxConstraints(
            minWidth: ConnectiveTheme.controlHeight,
            minHeight: ConnectiveTheme.controlHeight,
          ),
          contentPadding:
              const EdgeInsets.symmetric(horizontal: ConnectiveTheme.s12),
          border: outline(t.hairline),
          enabledBorder: outline(t.hairline),
          focusedBorder: outline(t.accent),
          disabledBorder: outline(t.hairline),
          errorBorder: outline(t.danger),
          focusedErrorBorder: outline(t.danger),
        ),
      ),
    );
  }
}

/// Dismissible message banner with a soft semantic wash.
class ErrorBanner extends StatelessWidget {
  final String message;
  final VoidCallback onDismiss;

  const ErrorBanner(
      {super.key, required this.message, required this.onDismiss});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: ConnectiveTheme.s10),
      decoration: BoxDecoration(
        color: t.dangerTint,
        borderRadius: BorderRadius.circular(ConnectiveTheme.rSm),
        border: Border.all(color: t.danger.withValues(alpha: 0.32)),
      ),
      padding: const EdgeInsets.fromLTRB(
        ConnectiveTheme.s12,
        ConnectiveTheme.s8,
        ConnectiveTheme.s8,
        ConnectiveTheme.s8,
      ),
      child: Row(
        children: [
          Icon(
            Icons.error_outline,
            color: t.danger,
            size: ConnectiveTheme.s18,
          ),
          const SizedBox(width: ConnectiveTheme.s10),
          Expanded(
              child:
                  Text(message, style: t.body.copyWith(color: t.textPrimary))),
          IconButton(
            icon: const Icon(
              Icons.close,
              size: ConnectiveTheme.s16,
            ),
            onPressed: onDismiss,
            tooltip: 'Dismiss',
          ),
        ],
      ),
    );
  }
}

/// Loading row with a warm spinner and breathing label.
class LoadingRow extends StatelessWidget {
  final String label;

  const LoadingRow({super.key, required this.label});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: ConnectiveTheme.s18),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          SizedBox(
            width: ConnectiveTheme.s15,
            height: ConnectiveTheme.s15,
            child: CircularProgressIndicator(
              strokeWidth: ConnectiveTheme.strokeThick,
              color: t.accent,
            ),
          ),
          const SizedBox(width: ConnectiveTheme.s10),
          Text(label, style: t.caption.copyWith(color: t.textSecondary)),
        ],
      ),
    );
  }
}

/// Generic informational banner with a semantic accent.
class ToneBanner extends StatelessWidget {
  final IconData icon;
  final String message;
  final Color tone;
  final Widget? action;

  const ToneBanner({
    super.key,
    required this.icon,
    required this.message,
    required this.tone,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: ConnectiveTheme.s10),
      padding: const EdgeInsets.fromLTRB(ConnectiveTheme.s14,
          ConnectiveTheme.s11, ConnectiveTheme.s12, ConnectiveTheme.s11),
      decoration: BoxDecoration(
        color: tone.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(ConnectiveTheme.rSm),
        border: Border.all(color: tone.withValues(alpha: 0.28)),
      ),
      child: Row(
        children: [
          Icon(icon, color: tone, size: ConnectiveTheme.s18),
          const SizedBox(width: ConnectiveTheme.s10),
          Expanded(
              child:
                  Text(message, style: t.body.copyWith(color: t.textPrimary))),
          if (action != null) action!,
        ],
      ),
    );
  }
}

/// Health indicator with a soft pill: color AND text, never color alone.
class HealthBadge extends StatelessWidget {
  final String health;
  final bool compact;

  const HealthBadge({super.key, required this.health, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final Color c;
    final String label;
    switch (health) {
      case 'healthy':
        c = t.success;
        label = 'Healthy';
        break;
      case 'degraded':
        c = t.warning;
        label = 'Degraded';
        break;
      case 'unhealthy':
        c = t.danger;
        label = 'Offline';
        break;
      default:
        c = t.textTertiary;
        label = 'Unknown';
        break;
    }
    return Semantics(
      label: 'Health: $label',
      child: Container(
        padding: EdgeInsets.symmetric(
            horizontal: compact ? ConnectiveTheme.s7 : ConnectiveTheme.s8,
            vertical: ConnectiveTheme.s3),
        decoration: BoxDecoration(
          color: c.withValues(alpha: 0.07),
          borderRadius: BorderRadius.circular(ConnectiveTheme.rPill),
          border: Border.all(color: c.withValues(alpha: 0.20)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: ConnectiveTheme.s5,
              height: ConnectiveTheme.s5,
              decoration: BoxDecoration(color: c, shape: BoxShape.circle),
            ),
            const SizedBox(width: ConnectiveTheme.s5),
            Text(
              label,
              style: TextStyle(
                fontSize:
                    compact ? ConnectiveTheme.fs10_5 : ConnectiveTheme.fs11,
                fontWeight: FontWeight.w600,
                color: c,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Functional dual-series traffic graph: two smooth lines, three gridlines,
/// y-axis peak labels, four time labels and a hover readout. There is
/// deliberately no legend: the Down/Up stat icons above the chart use
/// the same colours as the lines.
class TrafficGraph extends StatefulWidget {
  final List<double> down;
  final List<double> up;

  /// Wall-clock time of each sample, aligned index-for-index with
  /// [down]/[up]. Axis and hover readouts use the real sample times —
  /// never "now minus index", which lies as soon as the sampling rate
  /// is not exactly one sample per second.
  final List<DateTime> times;
  final String downLabel;
  final String upLabel;
  final int windowSec;

  const TrafficGraph({
    super.key,
    required this.down,
    required this.up,
    required this.times,
    required this.downLabel,
    required this.upLabel,
    this.windowSec = 60,
  });

  @override
  State<TrafficGraph> createState() => _TrafficGraphState();
}

const Duration _chartGlideDuration = ConnectiveMotion.chartGlide;
const Duration _chartPeakDuration = ConnectiveMotion.chartPeak;
const double _chartHeight = 150;
const double _chartAxisWidth = 56;
const double _chartAxisGap = ConnectiveTheme.s8;
const double _chartLabelSize = 11;

class _TrafficGraphState extends State<TrafficGraph>
    with SingleTickerProviderStateMixin {
  int? _hover;
  late final AnimationController _glide;

  @override
  void initState() {
    super.initState();
    _glide = AnimationController(
      vsync: this,
      duration: _chartGlideDuration,
    )..forward();
  }

  @override
  void didUpdateWidget(covariant TrafficGraph oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!listEquals(oldWidget.down, widget.down) ||
        !listEquals(oldWidget.up, widget.up) ||
        !listEquals(oldWidget.times, widget.times)) {
      _glide.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _glide.dispose();
    super.dispose();
  }

  List<double> _window(List<double> values) {
    if (values.length <= widget.windowSec) return values;
    return values.sublist(values.length - widget.windowSec);
  }

  List<DateTime> _windowTimes(List<DateTime> values) {
    if (values.length <= widget.windowSec) return values;
    return values.sublist(values.length - widget.windowSec);
  }

  static String _clock(DateTime time) {
    final h = time.hour.toString().padLeft(2, '0');
    final m = time.minute.toString().padLeft(2, '0');
    final s = time.second.toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  static String _rateAt(List<double> values, int index) {
    if (values.isEmpty) return '—';
    final i = index.clamp(0, values.length - 1);
    return ConnectiveTheme.rate(values[i].round());
  }

  static String _axisRate(double bps) {
    if (bps < 1024) return '${bps.toStringAsFixed(0)} B/s';
    if (bps < 1024 * 1024) {
      final kb = bps / 1024;
      return '${kb >= 100 ? kb.toStringAsFixed(0) : kb.toStringAsFixed(1)} KB/s';
    }
    return '${(bps / 1048576).toStringAsFixed(1)} MB/s';
  }

  static double _nicePeak(double peak) {
    // Autoscale to the visible window's max with 20% headroom, floored
    // at 100 KB/s so a quiet KB/s trickle still reads on a sane axis
    // (and the axis never tops out at a fixed 5 MB/s).
    final target = peak * 1.2;
    if (target <= 102400) return 102400;
    const steps = <double>[
      102400,
      204800,
      512000,
      1048576,
      2097152,
      5242880,
      10485760,
      20971520,
      52428800,
      104857600
    ];
    for (final s in steps) {
      if (target <= s) return s;
    }
    return (target / 104857600).ceilToDouble() * 104857600;
  }

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final down = _window(widget.down);
    final up = _window(widget.up);
    final times = _windowTimes(widget.times);
    final sampleCount = math.max(down.length, up.length);
    final hasData = down.isNotEmpty || up.isNotEmpty;
    final idle = !hasData ||
        (down.every((value) => value <= 0) && up.every((value) => value <= 0));
    var rawPeak = 0.0;
    for (final value in [...down, ...up]) {
      if (value > rawPeak) rawPeak = value;
    }
    final peak = idle ? 1.0 : _nicePeak(rawPeak <= 0 ? 1.0 : rawPeak);
    final reduce = MediaQuery.maybeOf(context)?.disableAnimations ?? false;

    final maxLabel = idle ? '' : _axisRate(peak);
    final midLabel = idle ? '' : _axisRate(peak / 2);
    final zeroLabel = idle ? '' : _axisRate(0);

    final showTimeAxis = !idle && times.length >= 2;
    return SizedBox(
      height: _chartHeight,
      child: Padding(
        padding: const EdgeInsets.all(ConnectiveTheme.s16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: _chartAxisWidth,
                    child: idle
                        ? const SizedBox.shrink()
                        : Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _axisLabel(t, maxLabel),
                              _axisLabel(t, midLabel),
                              _axisLabel(t, zeroLabel),
                            ],
                          ),
                  ),
                  const SizedBox(width: _chartAxisGap),
                  Expanded(
                    child: _plot(
                      t,
                      down: down,
                      up: up,
                      times: times,
                      sampleCount: sampleCount,
                      idle: idle,
                      peak: peak,
                      reduce: reduce,
                    ),
                  ),
                ],
              ),
            ),
            if (showTimeAxis) ...[
              const SizedBox(height: ConnectiveTheme.s4),
              Row(
                children: [
                  const SizedBox(width: _chartAxisWidth + _chartAxisGap),
                  Expanded(child: _timeLabels(t, times, sampleCount)),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _plot(
    ConnectiveTheme t, {
    required List<double> down,
    required List<double> up,
    required List<DateTime> times,
    required int sampleCount,
    required bool idle,
    required double peak,
    required bool reduce,
  }) {
    return LayoutBuilder(
      builder: (context, box) {
        final width = box.maxWidth;
        final dxUnit = sampleCount > 1 ? width / (sampleCount - 1) : width;
        // One sample of rightward offset at the start of each glide, settling
        // back to zero. This makes the freshly shifted series slide left from
        // its previous positions to the current ones and come to rest aligned
        // with the plot edges.
        return MouseRegion(
          onHover: (event) {
            if (sampleCount < 2 || width <= 0) return;
            final offset = reduce ? 0.0 : 1 - _glide.value;
            final raw =
                (event.localPosition.dx / width * (sampleCount - 1) - offset)
                    .round();
            final index = raw.clamp(0, sampleCount - 1);
            if (index != _hover) setState(() => _hover = index);
          },
          onExit: (_) => setState(() => _hover = null),
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(begin: peak, end: peak),
            duration: reduce ? Duration.zero : _chartPeakDuration,
            curve: ConnectiveMotion.standard,
            builder: (context, animatedPeak, _) {
              return AnimatedBuilder(
                animation: _glide,
                builder: (context, _) {
                  final offset = reduce ? 0.0 : 1 - _glide.value;
                  return Stack(
                    clipBehavior: Clip.hardEdge,
                    fit: StackFit.expand,
                    children: [
                      CustomPaint(
                        painter: _TrafficPainter(
                          down: down,
                          up: up,
                          peak: animatedPeak,
                          offset: offset,
                          idle: idle,
                          gridColor: t.divider,
                          downColor: t.chartDown,
                          upColor: t.chartUp,
                        ),
                      ),
                      if (idle)
                        Center(
                          child: Text(
                            'No traffic data',
                            style: t.caption.copyWith(color: t.textTertiary),
                          ),
                        ),
                      if (_hover != null && !idle && sampleCount > 1)
                        _hoverTooltip(
                          t,
                          down: down,
                          up: up,
                          times: times,
                          dxUnit: dxUnit,
                          offset: offset,
                          index: _hover!.clamp(0, sampleCount - 1),
                          width: width,
                        ),
                    ],
                  );
                },
              );
            },
          ),
        );
      },
    );
  }

  Widget _hoverTooltip(
    ConnectiveTheme t, {
    required List<double> down,
    required List<double> up,
    required List<DateTime> times,
    required double dxUnit,
    required double offset,
    required int index,
    required double width,
  }) {
    final sampleX = ((index + offset) * dxUnit).clamp(0.0, width);
    final left = (sampleX - ConnectiveTheme.chartTooltipMaxWidth / 2)
        .clamp(0.0, math.max(0.0, width - ConnectiveTheme.chartTooltipMaxWidth))
        .toDouble();
    final time = index < times.length ? _clock(times[index]) : '—';
    return Positioned(
      left: left,
      top: ConnectiveTheme.s4,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
            maxWidth: ConnectiveTheme.chartTooltipMaxWidth),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(ConnectiveTheme.rPill),
            border: Border.all(
              color: t.border,
              width: ConnectiveTheme.borderWidth,
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: ConnectiveTheme.s8,
              vertical: ConnectiveTheme.s4,
            ),
            child: Text(
              '$time   ↓ ${_rateAt(down, index)}   ↑ ${_rateAt(up, index)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: t.caption.copyWith(
                color: t.textPrimary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _timeLabels(
    ConnectiveTheme t,
    List<DateTime> times,
    int sampleCount,
  ) {
    if (times.length < 2) return const SizedBox.shrink();
    // Use distinct, evenly spaced, monotonic timestamps (D7): pick 4 slots
    // across the real sample window and only show a label when it differs
    // from the previous one to avoid identical stamps.
    String labelAt(int slot) {
      final index =
          ((times.length - 1) * slot / 3).round().clamp(0, times.length - 1);
      return _clock(times[index]);
    }

    final labels = <String>[for (var i = 0; i < 4; i++) labelAt(i)];
    // de-dup adjacent identical labels (can happen with low-res samples)
    for (var i = 1; i < labels.length; i++) {
      if (labels[i] == labels[i - 1]) labels[i] = '';
    }
    return Row(
      children: [
        for (var slot = 0; slot < 4; slot++)
          Expanded(
            child: Align(
              alignment: slot == 0
                  ? Alignment.centerLeft
                  : slot == 3
                      ? Alignment.centerRight
                      : Alignment.center,
              child: Text(
                labels[slot],
                maxLines: 1,
                softWrap: false,
                style: _axisStyle(t),
              ),
            ),
          ),
      ],
    );
  }

  TextStyle _axisStyle(ConnectiveTheme t) => t.caption.copyWith(
        fontSize: _chartLabelSize,
        color: t.textTertiary,
        fontFeatures: const [FontFeature.tabularFigures()],
      );

  /// Y-axis labels stay on one line; if the fallback font is wide the label
  /// scales down rather than wrapping and pushing the gutter out of bounds.
  Widget _axisLabel(ConnectiveTheme t, String text) => FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text(
          text,
          maxLines: 1,
          softWrap: false,
          style: _axisStyle(t),
        ),
      );
}

class _TrafficPainter extends CustomPainter {
  final List<double> down;
  final List<double> up;
  final double peak;
  final double offset;
  final bool idle;
  final Color gridColor;
  final Color downColor;
  final Color upColor;

  _TrafficPainter({
    required this.down,
    required this.up,
    required this.peak,
    required this.offset,
    required this.idle,
    required this.gridColor,
    required this.downColor,
    required this.upColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    final baseline = size.height - 0.5;

    if (idle || peak <= 0) {
      canvas.drawLine(
        Offset(0, baseline),
        Offset(size.width, baseline),
        grid,
      );
      return;
    }

    for (var i = 0; i < 3; i++) {
      final y = i == 0
          ? 0.5
          : i == 1
              ? size.height / 2
              : baseline;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }

    final sampleCount = math.max(down.length, up.length);
    if (sampleCount < 2) return;
    final dx = size.width / (sampleCount - 1);
    _stroke(canvas, size, down, downColor, dx);
    _stroke(canvas, size, up, upColor, dx);
  }

  void _stroke(
    Canvas canvas,
    Size size,
    List<double> values,
    Color color,
    double dx,
  ) {
    if (values.length < 2) return;
    final points = <Offset>[];
    for (var i = 0; i < values.length; i++) {
      final value = values[i].clamp(0.0, peak);
      final x = (i + offset) * dx;
      final y = (size.height - 0.5) -
          (value / peak) * math.max(0.0, size.height - 1.0);
      points.add(Offset(x, y));
    }
    // Carry the last value one sample to the right so the gliding line still
    // reaches the right edge instead of exposing a blank strip while the
    // 1-second offset animates. At rest it sits just outside the clip.
    points.add(
      Offset(
        (values.length + offset) * dx,
        points.last.dy,
      ),
    );
    final line = _monotonePath(points);
    // Very faint fill under the line (max 8% opacity) so the two series
    // read without a legend or heavy areas.
    final fill = Path.from(line)
      ..lineTo(points.last.dx, size.height - 0.5)
      ..lineTo(points.first.dx, size.height - 0.5)
      ..close();
    canvas.drawPath(
      fill,
      Paint()
        ..color = color.withValues(alpha: 0.08)
        ..style = PaintingStyle.fill,
    );
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round,
    );
  }

  /// Fritsch–Carlson monotone cubic interpolation: smooth, but never
  /// overshoots a sample — so a throughput line can never dip below zero.
  static Path _monotonePath(List<Offset> points) {
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    final count = points.length;
    if (count < 2) return path;
    final dx = points[1].dx - points[0].dx;
    if (dx <= 0) {
      for (var i = 1; i < count; i++) {
        path.lineTo(points[i].dx, points[i].dy);
      }
      return path;
    }

    final delta = List<double>.filled(count - 1, 0);
    for (var i = 0; i < count - 1; i++) {
      delta[i] = (points[i + 1].dy - points[i].dy) / dx;
    }

    final slope = List<double>.filled(count, 0);
    slope[0] = delta[0];
    slope[count - 1] = delta[count - 2];
    for (var i = 1; i < count - 1; i++) {
      if (delta[i - 1] * delta[i] <= 0) {
        slope[i] = 0;
      } else {
        slope[i] = (delta[i - 1] + delta[i]) / 2;
      }
    }

    for (var i = 0; i < count - 1; i++) {
      if (delta[i] == 0) {
        slope[i] = 0;
        slope[i + 1] = 0;
        continue;
      }
      final a = slope[i] / delta[i];
      final b = slope[i + 1] / delta[i];
      final sum = a * a + b * b;
      if (sum > 9) {
        final tau = 3 / math.sqrt(sum);
        slope[i] = tau * a * delta[i];
        slope[i + 1] = tau * b * delta[i];
      }
    }

    for (var i = 0; i < count - 1; i++) {
      final c1 = Offset(
        points[i].dx + dx / 3,
        points[i].dy + slope[i] * dx / 3,
      );
      final c2 = Offset(
        points[i + 1].dx - dx / 3,
        points[i + 1].dy - slope[i + 1] * dx / 3,
      );
      path.cubicTo(
        c1.dx,
        c1.dy,
        c2.dx,
        c2.dy,
        points[i + 1].dx,
        points[i + 1].dy,
      );
    }
    return path;
  }

  @override
  bool shouldRepaint(covariant _TrafficPainter oldDelegate) =>
      !listEquals(oldDelegate.down, down) ||
      !listEquals(oldDelegate.up, up) ||
      oldDelegate.peak != peak ||
      oldDelegate.offset != offset ||
      oldDelegate.idle != idle ||
      oldDelegate.gridColor != gridColor ||
      oldDelegate.downColor != downColor ||
      oldDelegate.upColor != upColor;
}
