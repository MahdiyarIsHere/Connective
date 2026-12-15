import 'package:flutter/material.dart';

import '../../l10n/labels.dart';
import '../theme.dart';
import 'bento.dart';

class LayoutToolbar extends StatelessWidget {
  const LayoutToolbar(this.controller, {super.key, this.onAppearance});
  final BentoController controller;
  final VoidCallback? onAppearance;

  @override
  Widget build(BuildContext context) {
    final t = context.palette;
    String label(String text) => localized(context, text);
    return Container(
      margin: const EdgeInsets.only(bottom: C.md),
      padding: const EdgeInsets.symmetric(horizontal: C.lg, vertical: C.md),
      decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(C.rLg),
          border: Border.all(color: t.border)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final layout in DashboardLayout.values)
                _preset(context, layout),
              if (onAppearance != null)
                TextButton.icon(
                    onPressed: onAppearance,
                    icon: const Icon(Icons.palette_outlined, size: 18),
                    label: Text(label('Appearance'))),
              IconButton(
                  tooltip: label('Undo'),
                  onPressed: controller.canUndo ? controller.undo : null,
                  icon: const Icon(Icons.undo_rounded, size: 20)),
              IconButton(
                  tooltip: label('Redo'),
                  onPressed: controller.canRedo ? controller.redo : null,
                  icon: const Icon(Icons.redo_rounded, size: 20)),
              TextButton(
                  onPressed: controller.cancelEdits,
                  child: Text(label('Cancel'))),
            ]),
        const SizedBox(height: 6),
        Text(label('Drag a title to move a panel or its corner to resize.'),
            style: t.caption),
      ]),
    );
  }

  Widget _preset(BuildContext context, DashboardLayout layout) {
    final t = context.palette;
    final active = controller.matches(layout);
    final name = switch (layout) {
      DashboardLayout.balanced => 'Balanced',
      DashboardLayout.serversFirst => 'Servers first',
      DashboardLayout.monitor => 'Traffic first',
      DashboardLayout.minimal => 'Minimal',
    };
    Widget tile(int span, bool highlight) => Expanded(
        flex: span,
        child: Container(
          margin: const EdgeInsets.all(1),
          decoration: BoxDecoration(
              color:
                  highlight ? t.accent : t.textSecondary.withValues(alpha: .42),
              borderRadius: BorderRadius.circular(2)),
        ));
    final serversFirst = layout == DashboardLayout.serversFirst;
    final monitor = layout == DashboardLayout.monitor;
    return Semantics(
        selected: active,
        child: OutlinedButton.icon(
          key: Key('layout-${layout.name}'),
          style: OutlinedButton.styleFrom(
            backgroundColor: active ? t.accentTint : t.surface,
            foregroundColor: active ? t.accent : t.textPrimary,
            side: BorderSide(color: active ? t.accent : t.border),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          onPressed: () => controller.applyPreset(layout),
          icon: SizedBox(
              width: 32,
              height: 24,
              child: Column(children: [
                if (serversFirst) tile(3, true),
                Expanded(
                    flex: monitor ? 3 : 2,
                    child: Row(children: [
                      if (layout != DashboardLayout.minimal)
                        tile(monitor ? 7 : 5, !serversFirst),
                      tile(monitor ? 5 : 7, layout == DashboardLayout.minimal),
                    ])),
                if (!serversFirst) tile(2, false),
              ])),
          label: Text(localized(context, name)),
        ));
  }
}
