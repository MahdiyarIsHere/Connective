import 'package:flutter/material.dart';

import '../components/server_dialogs.dart';
import '../state/app_store.dart';
import 'server_order.dart' show tr;

String manualServersHint(BuildContext context) => tr(
    context,
    'Use + to add one or more server links.',
    'برای افزودن یک یا چند پیوند سرور، + را بزنید.');

/// Switches which list is displayed. Changing lists never selects a server.
class ServerSourceTabs extends StatelessWidget {
  const ServerSourceTabs(
      {super.key, required this.manual, required this.onChanged});

  final bool manual;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget tab(bool value, String label) {
      final active = manual == value;
      return Expanded(
          child: Semantics(
        selected: active,
        inMutuallyExclusiveGroup: true,
        child: OutlinedButton(
          key: Key(value ? 'manual-servers-tab' : 'subscriptions-tab'),
          onPressed: () {
            if (!active) onChanged(value);
          },
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 40),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            foregroundColor: active ? colors.primary : colors.onSurfaceVariant,
            backgroundColor: active
                ? colors.primary.withValues(alpha: .12)
                : colors.onSurface.withValues(alpha: .03),
            side: BorderSide(
                color: active ? colors.primary : colors.outlineVariant),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
          ),
          child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(label,
                  maxLines: 1,
                  style: const TextStyle(fontWeight: FontWeight.w600))),
        ),
      ));
    }

    return Row(children: [
      tab(false, tr(context, 'Subscriptions', 'اشتراک‌ها')),
      const SizedBox(width: 8),
      tab(true, tr(context, 'Manual Servers', 'سرورهای دستی')),
    ]);
  }
}

class ManualServerButton extends StatelessWidget {
  const ManualServerButton(
      {super.key, required this.store, required this.onAdded});
  final AppStore store;
  final VoidCallback onAdded;

  @override
  Widget build(BuildContext context) {
    PopupMenuItem<bool> option(bool clipboard, IconData icon, String label) =>
        PopupMenuItem(
            value: clipboard,
            child: Row(children: [
              Icon(icon, size: 19),
              const SizedBox(width: 10),
              Flexible(child: Text(label)),
            ]));
    return PopupMenuButton<bool>(
      key: const Key('manual-add'),
      tooltip: tr(context, 'Add manual servers', 'افزودن سرور دستی'),
      icon: const Icon(Icons.add),
      style: IconButton.styleFrom(
          backgroundColor: Theme.of(context).colorScheme.primaryContainer,
          foregroundColor: Theme.of(context).colorScheme.onPrimaryContainer),
      position: PopupMenuPosition.under,
      itemBuilder: (c) => [
        option(true, Icons.content_paste,
            tr(c, 'Add from clipboard', 'افزودن از کلیپ‌بورد')),
        option(false, Icons.edit_note,
            tr(c, 'Write/paste manually', 'نوشتن یا چسباندن دستی')),
      ],
      onSelected: (clipboard) async {
        final added = clipboard
            ? await importManualClipboard(context, store)
            : await showImportDialog(context, store);
        if (added && context.mounted) onAdded();
      },
    );
  }
}
