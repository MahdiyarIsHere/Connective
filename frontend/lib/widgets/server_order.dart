import 'package:flutter/material.dart';
import '../state/app_store.dart';
import '../state/insights.dart';

String tr(BuildContext c, String en, String fa) =>
    Localizations.localeOf(c).languageCode == 'fa' ? fa : en;

const _fa = {
  'original': 'ترتیب اولیه',
  'latency': 'تأخیر',
  'download': 'سرعت دانلود',
  'balanced': 'متعادل',
  'gaming': 'بازی',
  'streaming': 'پخش ویدیو',
  'stable': 'پایداری',
  'country': 'کشور',
  'name': 'نام',
  'favorites': 'علاقه‌مندی‌ها',
  'recent': 'اتصال اخیر'
};

class ServerOrder extends StatelessWidget {
  const ServerOrder(this.store, {super.key, this.compact = false, this.onSort});
  final VoidCallback? onSort;
  final AppStore store;
  final bool compact;
  @override
  Widget build(BuildContext context) {
    String label(String k) => tr(context, sortLabels[k] ?? k, _fa[k] ?? k);
    return PopupMenuButton<String>(
        tooltip: tr(context, 'Sort servers', 'مرتب‌سازی سرورها'),
        initialValue: store.serverSort,
        onSelected: (v) {
          onSort?.call();
          store.setServerSort(v);
        },
        itemBuilder: (_) => [
              for (final k in sortLabels.keys)
                CheckedPopupMenuItem(
                    value: k,
                    checked: store.serverSort == k,
                    child: Text(label(k)))
            ],
        child: Padding(
            padding: const EdgeInsets.all(8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.sort, size: 20),
              if (!compact) Text('  ${label(store.serverSort)}')
            ])));
  }
}
