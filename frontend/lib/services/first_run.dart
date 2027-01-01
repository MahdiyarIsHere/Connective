import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'android_bridge.dart';
import 'backend_launcher.dart';

// Check before the daemon, notifier or Insights can create fresh state.
// An old install with zero servers is still an existing installation.
class FirstRun {
  static const marker = 'setup.offered';

  static Future<bool> check({AndroidBridge? bridge}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getKeys().isNotEmpty) return false;
      if (bridge != null) {
        if ((await bridge.installInfo())['fresh'] != true) return false;
      } else if (hasData(File(BackendLauncher.socketPath()).parent)) {
        return false;
      }
      return await prefs.setBool(marker, true);
    } catch (_) {
      // Do not put existing users through setup on a storage error.
      return false;
    }
  }

  static bool hasData(Directory dir) => [
        'servers',
        'settings',
        'subscriptions',
        'selection',
        'ui_state',
        'test_results',
        'update_cache'
      ].any((key) => File(p.join(dir.path, '$key.json')).existsSync());
}
