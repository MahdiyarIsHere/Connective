import 'package:flutter/material.dart';

import '../services/android_bridge.dart';
import '../state/app_store.dart';
import 'server_order.dart';

Map<String, String> serverChoices(AppStore store) => {
      for (final (i, s) in store.servers.indexed)
        if (!s.isInfoEntry) s.id: store.private ? '•••• ${i + 1}' : s.rawName,
    };

Future<String?> pickApp(BuildContext context, AppStore store) async {
  final client = store.client;
  final mobile = client is AndroidBridge;
  final choices = <String, String>{};
  try {
    if (mobile) {
      if (((await client.installInfo())['sdk'] as int) < 29) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(tr(
                  context,
                  'App identification requires Android 10 or later.',
                  'شناسایی برنامه به اندروید ۱۰ به بالا نیاز دارد.'))));
        }
        return null;
      }
      for (final a in await client.installedApps()) {
        choices[a['packageName'] as String] =
            a['label'] as String? ?? a['packageName'] as String;
      }
    } else {
      await store.refreshRunningApps();
      for (final a in store.runningApps) {
        choices[a.id] = a.displayName;
      }
    }
  } catch (_) {
    choices.clear();
  }
  if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) {
    return null;
  }
  return pickItem(
      context,
      mobile
          ? tr(context, 'Installed apps', 'برنامه‌های نصب شده')
          : tr(context, 'Running apps', 'برنامه‌های در حال اجرا'),
      choices,
      apps: true);
}

Future<String?> pickItem(
    BuildContext context, String title, Map<String, String> choices,
    {bool apps = false}) {
  var query = '';
  return showDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(builder: (context, set) {
            final rows = choices.entries
                .where((e) => '${e.value} ${apps ? e.key : ''}'
                    .toLowerCase()
                    .contains(query))
                .toList();
            return Dialog(
                insetPadding: const EdgeInsets.all(16),
                child: ConstrainedBox(
                    constraints:
                        const BoxConstraints(maxHeight: 540, maxWidth: 460),
                    child: Column(children: [
                      ListTile(
                          title: Text(title,
                              style: Theme.of(c).textTheme.titleLarge),
                          trailing: const CloseButton()),
                      Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: TextField(
                              onChanged: (v) =>
                                  set(() => query = v.trim().toLowerCase()),
                              decoration: InputDecoration(
                                  hintText: tr(c, 'Search', 'جستجو'),
                                  prefixIcon: const Icon(Icons.search)))),
                      const SizedBox(height: 8),
                      Expanded(
                          child: rows.isEmpty
                              ? Center(
                                  child: Text(choices.isEmpty
                                      ? tr(
                                          c,
                                          'Nothing available. Try again later.',
                                          'چیزی پیدا نشد. دوباره تلاش کنید.')
                                      : tr(c, 'No matches',
                                          'نتیجه‌ای یافت نشد')))
                              : ListView.builder(
                                  itemCount: rows.length,
                                  itemBuilder: (_, i) {
                                    final e = rows[i];
                                    return ListTile(
                                        leading: Icon(apps
                                            ? Icons.apps_rounded
                                            : Icons.dns_outlined),
                                        title: Text(e.value),
                                        subtitle: apps && e.value != e.key
                                            ? Text(e.key)
                                            : null,
                                        onTap: () {
                                          if (ModalRoute.isCurrentOf(c) ==
                                              true) {
                                            Navigator.pop(c, e.key);
                                          }
                                        });
                                  })),
                    ])));
          }));
}
