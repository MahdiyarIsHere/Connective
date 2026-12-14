import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Desktop/Android notifications (§23): connected, unexpected
/// disconnect, failover, subscription update success/failure. Only
/// state transitions and update completions notify (never spam).
/// Failures are SURFACED via [onFailure] (wired to the store's
/// lastError) instead of swallowed into _ready=false silence.
class Notifier {
  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static bool _ready = false;
  static int _nextId = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// Surface init/show failures (permission denied, plugin missing).
  static void Function(String message)? onFailure;

  /// Notification tap/action callback (payload from show()).
  static void Function(String? payload)? onResponse;

  static final String _exePath = Platform.resolvedExecutable;

  /// Initialize once at startup. Never throws; failure is reported
  /// through [onFailure] and [ready] stays false.
  static Future<void> init() async {
    try {
      final settings = InitializationSettings(
        linux: const LinuxInitializationSettings(
            defaultActionName: 'Open Connective'),
        // Android: status transitions (connect/failover). The VPN
        // foreground notification itself is owned by the VpnService.
        android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
        // Windows: REQUIRED — without windows settings the plugin
        // throws ArgumentError on initialize and notifications were
        // silently dead. guid is a fixed activation GUID for this
        // app; the plugin registers the AUMID for toast display.
        windows: WindowsInitializationSettings(
          appName: 'Connective',
          appUserModelId: 'calledLifelss.Connective.Desktop',
          guid: '0CA625BD-A143-4F59-8C06-ADEC3D96B62D',
          iconPath: _exePath,
        ),
      );
      await _plugin.initialize(
        settings: settings,
        onDidReceiveNotificationResponse: (resp) {
          onResponse?.call(resp.payload);
        },
      );
      _ready = true;
      if (Platform.isAndroid) await requestPermission();
    } catch (e) {
      _ready = false;
      debugPrint('Notifier.init failed: $e');
      onFailure?.call('Notifications unavailable: $e');
    }
  }

  /// Android 13+ runtime permission (POST_NOTIFICATIONS was declared
  /// but never requested — notifications stayed silently denied).
  /// No-op off Android. Returns the grant state when known.
  static Future<bool?> requestPermission() async {
    if (!Platform.isAndroid) return null;
    try {
      final android = _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
      final granted = await android?.requestNotificationsPermission() ?? true;
      if (granted != true) {
        onFailure?.call(
            'Notification permission denied — enable it in system settings to receive status notifications.');
      }
      return granted;
    } catch (e) {
      debugPrint('Notifier.requestPermission failed: $e');
      onFailure?.call('Notification permission request failed: $e');
      return null;
    }
  }

  static Future<void> show(String title, String body,
      {String payload = 'openApp'}) async {
    if (!_ready) return;
    try {
      await _plugin.show(
        id: _nextId++,
        title: title,
        body: body,
        payload: payload,
        notificationDetails: const NotificationDetails(
          linux: LinuxNotificationDetails(),
          android: AndroidNotificationDetails(
            'connective-status',
            'Status',
            importance: Importance.low,
          ),
          windows: WindowsNotificationDetails(),
        ),
      );
    } catch (e) {
      debugPrint('Notifier.show failed: $e');
      onFailure?.call('Notification failed to show: $e');
    }
  }

  /// Test hook: whether the backend accepted initialization.
  static bool get ready => _ready;
}
