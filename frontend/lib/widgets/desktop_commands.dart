import 'package:flutter/material.dart';
import '../models/connection_state.dart';
import '../l10n/labels.dart';
import '../pages/tools_page.dart';
import '../state/app_store.dart';
import 'server_order.dart';

Future<void> showCommands(BuildContext context, AppStore store,
    ValueChanged<int> navigate, VoidCallback compact) async {
  var query = '';
  final commands = <String, VoidCallback>{
    tr(context, 'Tools & insights', 'ابزارها و آمار'): () =>
        openTools(context, store),
    tr(context, 'Compact mode · Ctrl+M', 'نمای فشرده'): compact,
    for (final e in ['Dashboard', 'Routing', 'Settings', 'Logs'].indexed)
      localized(context, e.$2): () => navigate(e.$1),
    localized(
        context,
        ConnectionStates.hasSession(store.connectionState)
            ? 'Disconnect'
            : 'Connect'): store.toggleConnection,
    localized(context, 'Test delay'): store.testServers,
    localized(context, 'Refresh subscriptions'): store.updateSubscriptions,
  };
  final action = await showDialog<VoidCallback>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, set) {
            final entries = [
              for (final e in commands.entries)
                if (e.key.toLowerCase().contains(query)) e,
              if (!store.private)
                for (final server in store.servers
                    .where((s) =>
                        !s.isInfoEntry &&
                        s.displayName.toLowerCase().contains(query))
                    .take(50))
                  MapEntry(
                      '${localized(context, 'Connect')} · ${server.displayName}',
                      () => store.connectToServer(server.id))
            ];
            return AlertDialog(
                title: TextField(
                    autofocus: true,
                    decoration: InputDecoration(
                        hintText: tr(context, 'Find an action or server',
                            'جستجوی دستور یا سرور')),
                    onChanged: (v) => set(() => query = v.trim().toLowerCase()),
                    onSubmitted: (_) {
                      if (entries.isNotEmpty) {
                        Navigator.pop(context, entries.first.value);
                      }
                    }),
                content: SizedBox(
                    width: 480,
                    height: 340,
                    child: ListView(children: [
                      for (final item in entries)
                        ListTile(
                            title: Text(item.key),
                            onTap: () => Navigator.pop(context, item.value))
                    ])));
          }));
  if (context.mounted) action?.call();
}

class CompactPanel extends StatelessWidget {
  final AppStore store;
  final VoidCallback expand;
  const CompactPanel(this.store, this.expand, {super.key});
  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: store,
      builder: (context, _) => Material(
              child: Center(
                  child: ListTile(
            leading: IconButton.filled(
                tooltip: localized(
                    context,
                    ConnectionStates.hasSession(store.connectionState)
                        ? 'Disconnect'
                        : 'Connect'),
                onPressed: store.toggleConnection,
                icon: const Icon(Icons.power_settings_new)),
            title: Text(
                '${localized(context, ConnectionStates.label(store.connectionState))} · ${store.private ? '••••' : store.activeServer?.displayName ?? store.selectedServer?.displayName ?? '—'}',
                overflow: TextOverflow.ellipsis),
            subtitle: Text(
                '↓ ${(store.stats.downRate / 1e3).toStringAsFixed(1)} KB/s    ↑ ${(store.stats.upRate / 1e3).toStringAsFixed(1)} KB/s'),
            trailing: IconButton(
                tooltip: tr(context, 'Expand', 'باز کردن'),
                icon: const Icon(Icons.open_in_full),
                onPressed: expand),
          ))));
}
