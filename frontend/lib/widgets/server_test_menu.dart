import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import 'server_order.dart';

String downloadLimit(BuildContext context, int mb) => mb == 10
    ? context.l10n.downloadLimit
    : tr(context, 'Up to $mb MB per server', 'حداکثر $mb مگابایت برای هر سرور');

class ServerTestMenu extends StatelessWidget {
  const ServerTestMenu({
    super.key,
    required this.onDelay,
    required this.onDownload,
    this.onServices,
    required this.onStop,
    required this.color,
    this.count = 1,
    this.downloadMB = 10,
    this.compact = false,
  });

  final VoidCallback onDelay;
  final VoidCallback onDownload;
  final VoidCallback? onServices;
  final VoidCallback? onStop;
  final Color color;
  final int count;
  final int downloadMB;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final labels = context.l10n;
    if (onStop != null) {
      return IconButton(
        tooltip: labels.stopTests,
        icon: const Icon(Icons.stop_circle_outlined),
        color: color,
        onPressed: onStop,
      );
    }
    return PopupMenuButton<String>(
      tooltip: labels.serverTests,
      enabled: count > 0,
      padding: EdgeInsets.zero,
      icon: Icon(compact ? Icons.more_vert : Icons.speed,
          color: color, size: compact ? 18 : 22),
      onSelected: (mode) => switch (mode) {
        'services' => onServices?.call(),
        'download' => onDownload(),
        _ => onDelay()
      },
      itemBuilder: (_) => [
        if (onServices != null)
          PopupMenuItem(
              value: 'services',
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.travel_explore, color: color, size: 20),
                const SizedBox(width: 10),
                Flexible(
                    child: Text(tr(context, 'Test apps & websites',
                        'آزمایش برنامه‌ها و وب‌سایت‌ها')))
              ])),
        PopupMenuItem(value: 'delay', child: Text(labels.realDelay)),
        PopupMenuItem(
          value: 'download',
          height: 64,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(labels.downloadSpeed),
              Text(
                  '${downloadLimit(context, downloadMB)}${count > 1 ? ' × $count' : ''}',
                  style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
      ],
    );
  }
}
