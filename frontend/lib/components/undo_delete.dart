import 'package:flutter/material.dart';
import '../services/backup.dart';
import '../state/app_store.dart';
import '../widgets/server_order.dart';

Future<void> removeWithUndo(BuildContext context, AppStore store, String id,
    {bool subscription = false}) async {
  final messenger = ScaffoldMessenger.of(context);
  final removed = subscription
      ? tr(context, 'Subscription removed', 'اشتراک حذف شد')
      : tr(context, 'Server removed', 'سرور حذف شد');
  final undo = tr(context, 'Undo', 'بازگردانی');
  final failure = tr(context, 'Could not restore the deleted records.',
      'بازیابی موارد حذف شده ممکن نشد.');
  final unavailable = tr(
      context,
      'Could not prepare Undo. Nothing was deleted. Check the background service.',
      'امکان بازگردانی وجود ندارد. چیزی حذف نشد. سرویس را بررسی کنید.');
  late final Document doc;
  try {
    doc = await Backup.snapshot(store);
  } catch (_) {
    if (messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(unavailable)));
    }
    return;
  }
  final rows = (doc['servers'] as List)
      .where((s) => s[subscription ? 'subscriptionId' : 'id'] == id)
      .toList();
  final subs = (doc['subscriptions'] as List)
      .where((s) => subscription
          ? s['id'] == id
          : rows.any((row) => row['subscriptionId'] == s['id']))
      .toList();
  if (!context.mounted) return;
  if (subscription ? subs.isEmpty : rows.isEmpty) {
    messenger.showSnackBar(SnackBar(content: Text(unavailable)));
    return;
  }
  if (subscription) {
    await store.removeSubscription(id);
  } else {
    await store.removeServer(id);
  }
  if (!messenger.mounted) return;
  if (store.lastError != null) {
    messenger.showSnackBar(SnackBar(content: Text(store.lastError!)));
    return;
  }
  messenger.showSnackBar(SnackBar(
      content: Text(removed),
      action: SnackBarAction(
          label: undo,
          onPressed: () async {
            try {
              await Backup.restore(
                  store,
                  {
                    'subscriptions': subs,
                    'servers': rows,
                    'selectedServer': doc['selectedServer']
                  },
                  replace: false,
                  recordsOnly: true);
            } catch (_) {
              if (messenger.mounted) {
                messenger.showSnackBar(SnackBar(content: Text(failure)));
              }
            }
          })));
}
