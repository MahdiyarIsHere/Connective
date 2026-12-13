import 'package:flutter/material.dart';

import '../theme/connective_theme.dart';
import 'common.dart';

/// Flat progress meter used by the updater. A single solid fill on a neutral
/// track: no gradients, no glow.
class HoneyMeter extends StatelessWidget {
  final double value;
  final Color? color;
  final double height;

  const HoneyMeter({
    super.key,
    required this.value,
    this.color,
    this.height = 4,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return ClipRRect(
      borderRadius: BorderRadius.circular(height),
      child: SizedBox(
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: t.neutralChip),
            FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: value.clamp(0.0, 1.0),
              child: ColoredBox(color: color ?? t.accent),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shared modal frame: a flat surface, one hairline border, a dialog-only
/// shadow, an icon tile, title/subtitle and a sticky footer. Everything is
/// read from the active [ConnectiveTheme], so both palettes work.
class HoneyDialog extends StatelessWidget {
  final String title;
  final String? subtitle;
  final IconData icon;
  final Widget child;
  final List<Widget> actions;
  final double width;

  const HoneyDialog({
    super.key,
    required this.title,
    this.subtitle,
    this.icon = Icons.tune_rounded,
    required this.child,
    required this.actions,
    this.width = 470,
  });

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final size = MediaQuery.sizeOf(context);
    return Dialog(
      backgroundColor: ConnectiveTheme.transparent,
      elevation: ConnectiveTheme.s0,
      insetPadding: const EdgeInsets.symmetric(
        horizontal: ConnectiveTheme.s24,
        vertical: ConnectiveTheme.s24,
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: width,
          maxHeight: size.height * 0.86,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(ConnectiveTheme.rXl),
            border: Border.all(
              color: t.border,
              width: ConnectiveTheme.borderWidth,
            ),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(ConnectiveTheme.rXl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    ConnectiveTheme.s20,
                    ConnectiveTheme.s16,
                    ConnectiveTheme.s12,
                    ConnectiveTheme.s12,
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: ConnectiveTheme.s32,
                        height: ConnectiveTheme.s32,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: t.accentTint,
                          borderRadius:
                              BorderRadius.circular(ConnectiveTheme.rMd),
                        ),
                        child: Icon(icon,
                            size: ConnectiveTheme.s18, color: t.accent),
                      ),
                      const SizedBox(width: ConnectiveTheme.s12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.body.copyWith(
                                fontSize: ConnectiveTheme.fs18,
                                fontWeight: FontWeight.w700,
                                color: t.textPrimary,
                              ),
                            ),
                            if (subtitle != null) ...[
                              const SizedBox(height: ConnectiveTheme.s2),
                              Text(
                                subtitle!,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: t.caption.copyWith(
                                  color: t.textSecondary,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      CIconButton(
                        icon: Icons.close_rounded,
                        tooltip: 'Close',
                        size: ConnectiveTheme.s28,
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                ),
                Container(
                    height: ConnectiveTheme.borderWidth, color: t.divider),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(
                      ConnectiveTheme.s20,
                      ConnectiveTheme.s16,
                      ConnectiveTheme.s20,
                      ConnectiveTheme.s16,
                    ),
                    child: child,
                  ),
                ),
                Container(
                    height: ConnectiveTheme.borderWidth, color: t.divider),
                Container(
                  color: t.surfaceHover,
                  padding: const EdgeInsets.fromLTRB(
                    ConnectiveTheme.s20,
                    ConnectiveTheme.s12,
                    ConnectiveTheme.s20,
                    ConnectiveTheme.s12,
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      for (var i = 0; i < actions.length; i++) ...[
                        if (i > 0) const SizedBox(width: ConnectiveTheme.s8),
                        actions[i],
                      ],
                    ],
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
