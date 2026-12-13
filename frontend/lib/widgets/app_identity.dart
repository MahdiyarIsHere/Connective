import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Presentation only. Split rules always use the original process/package ID.
class AppIdentity {
  const AppIdentity(this.name, [this.icon]);
  final String name;
  final Uint8List? icon;

  factory AppIdentity.android(String package, Map<String, dynamic>? info) {
    final label = (info?['label'] as String?)?.trim();
    final encoded = info?['icon'];
    Uint8List? bytes;
    if (encoded is String && encoded.isNotEmpty) {
      try {
        bytes = base64Decode(encoded);
      } on FormatException {
        // A broken launcher icon should not hide the app.
      }
    }
    return AppIdentity(label == null || label.isEmpty ? package : label, bytes);
  }

  static const _channel = MethodChannel('dev.connective/app_identity');

  static Future<Map<String, AppIdentity>> desktop(List<String> ids) async {
    try {
      final results =
          await _channel.invokeMapMethod<String, dynamic>('lookup', ids) ??
              const {};
      return {
        for (final entry in results.entries)
          if (entry.value case {'label': final String label})
            entry.key: AppIdentity(label, entry.value['icon'] as Uint8List?),
      };
    } on MissingPluginException {
      return const {};
    } on PlatformException {
      return const {};
    }
  }

  static String desktopName(String id, String raw) {
    final name = raw.trim();
    if (name.isNotEmpty && name.toLowerCase() != id.toLowerCase()) {
      return name == 'Chromium Web Browser' ? 'Chromium' : name;
    }
    return switch (id.toLowerCase()) {
      'chromium-browser' || 'chromium' => 'Chromium',
      'firefox-bin' || 'firefox' => 'Firefox',
      'ai.opencode' => 'OpenCode',
      'bwrap' => 'Bubblewrap',
      'gdbus' => 'GDBus',
      'bash' => 'Bash',
      'chrome' => 'Google Chrome',
      'msedge' => 'Microsoft Edge',
      _ => name.isEmpty ? id : name[0].toUpperCase() + name.substring(1),
    };
  }
}

class AppLogo extends StatelessWidget {
  const AppLogo(this.bytes, {super.key, required this.size});
  final Uint8List? bytes;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final fallback = DecoratedBox(
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: .06),
        borderRadius: BorderRadius.circular(size * .24),
      ),
      child: Icon(Icons.apps_rounded,
          size: size * .6, color: colors.onSurfaceVariant),
    );
    return SizedBox.square(
      dimension: size,
      child: bytes == null || bytes!.isEmpty
          ? fallback
          : Image.memory(bytes!,
              fit: BoxFit.contain,
              excludeFromSemantics: true,
              errorBuilder: (_, __, ___) => fallback),
    );
  }
}
