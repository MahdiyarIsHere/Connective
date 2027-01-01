import 'dart:async';

import 'package:flutter/services.dart';

import 'backend_client.dart';

/// Android transport: MethodChannel for commands, EventChannel for the
/// event stream. Same method/event vocabulary as the desktop socket IPC
/// (docs/IPC_CONTRACT.md); the Kotlin layer
/// (ConnectiveVpnService + Bridge) forwards calls to the in-process Go
/// mobile engine and relays VPN lifecycle events back.
///
/// Nothing here reimplements networking/business logic — it only
/// transports frames. Connection state always originates from the Go
/// engine via events, exactly like the desktop daemon.
class AndroidBridge extends BackendClient {
  static const _methods = MethodChannel('connective/backend');
  static const _events = EventChannel('connective/events');

  Stream<Map<String, dynamic>>? _broadcast;
  bool _attached = false;

  /// Debug-prototype hook: observed with (method, durationMs, error?).
  /// Set by the debug log store; null in normal operation.
  void Function(String method, int durationMs, String? error)? callObserver;

  @override
  Stream<Map<String, dynamic>> get events {
    _broadcast ??= _events.receiveBroadcastStream().map((e) {
      if (e is Map) return Map<String, dynamic>.from(e);
      return <String, dynamic>{'type': 'event.unknown', 'payload': e};
    }).asBroadcastStream();
    return _broadcast!;
  }

  @override
  bool get isConnected => _attached;

  @override
  Future<void> connect(String address) async {
    // Address is meaningless on Android; attach = verify the native
    // service answers.
    await _methods.invokeMethod('backend.ping');
    _attached = true;
  }

  /// Ensure the system VPN consent is granted before a connect.
  ///
  /// Without prior consent libbox's openTun establish() returns null
  /// and the engine connect fails ("application is not prepared") —
  /// previously NO caller in the new UI ever invoked
  /// vpnPrepare/requestVpnConsent, so on a fresh install the dial
  /// tap always failed (invisibly: the dashboard never surfaced
  /// store.lastError). Returns true when consent is (now) granted.
  Future<bool>? _consentInFlight;
  Completer<void>? _pendingDial;

  void _cancelPendingDial() {
    _pendingDial?.complete();
    _pendingDial = null;
  }

  Future<bool> ensureVpnConsent() {
    // Single-flight: concurrent connects share one dialog/verdict.
    return _consentInFlight ??= _ensureVpnConsent().whenComplete(() {
      _consentInFlight = null;
    });
  }

  Future<bool> _ensureVpnConsent() async {
    Map<String, dynamic> prep;
    try {
      prep = await vpnPrepare();
    } catch (_) {
      return false;
    }
    if (prep['granted'] == true && prep['consentRequired'] == false) {
      return true;
    }
    // Consent required: subscribe BEFORE launching the system
    // dialog so a fast result cannot be missed, then wait for the
    // Kotlin side's event.vpnConsent verdict.
    final verdict =
        events.firstWhere((f) => f['type'] == 'event.vpnConsent').then((f) {
      final p = f['payload'];
      return p is Map && p['granted'] == true;
    }).onError((_, __) => false);
    try {
      await requestVpnConsent();
    } catch (_) {
      return false;
    }
    return verdict.timeout(const Duration(minutes: 2), onTimeout: () => false);
  }

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async {
    if (!_attached) {
      throw StateError('not connected to backend');
    }
    final t0 = DateTime.now();
    void observe(Object? error) {
      final obs = callObserver;
      if (obs == null) return;
      // Never forward payload values: share links and subscription
      // URLs carry secrets. Method + timing + error summary only.
      obs(
        method,
        DateTime.now().difference(t0).inMilliseconds,
        error?.toString(),
      );
    }

    if (method == 'connection.disconnect') _cancelPendingDial();
    if (method == 'connection.connect') {
      _cancelPendingDial();
      final pending = _pendingDial = Completer<void>();
      final granted = await Future.any([
        ensureVpnConsent(),
        pending.future.then((_) => false),
      ]);
      if (_pendingDial != pending) return {'state': 'disconnected'};
      _pendingDial = null;
      if (!granted || !_attached) {
        final err = Exception(
            'VPN permission was not granted. Tap Connect and allow the VPN prompt.');
        observe(err);
        throw err;
      }
    }
    try {
      final resp = await _methods.invokeMethod('backend.call', {
        'method': method,
        if (payload != null) 'payload': payload,
      }).timeout(_timeoutFor(method));
      if (resp is Map) {
        final m = Map<String, dynamic>.from(resp);
        if (m['error'] is String && (m['error'] as String).isNotEmpty) {
          final err = Exception(m['error'] as String);
          observe(err);
          throw err;
        }
        observe(null);
        return m['payload'];
      }
      observe(null);
      return resp;
    } on TimeoutException {
      final err = TimeoutException('ipc $method timed out');
      observe(err);
      throw err;
    } catch (e) {
      observe(e);
      rethrow;
    }
  }

  static Duration _timeoutFor(String method) {
    // Same budgets as the desktop client: connect probes + TUN +
    // verification take tens of seconds; subscription refresh has a
    // 5-minute engine-side budget.
    switch (method) {
      case 'connection.connect':
        return const Duration(seconds: 195);
      case 'connection.disconnect':
      case 'backup.restore':
        return const Duration(seconds: 60);
      case 'subscriptions.update':
      case 'subscriptions.add':
      case 'subscriptions.edit':
        return const Duration(seconds: 330);
      default:
        return const Duration(seconds: 10);
    }
  }

  @override
  Future<void> close() async {
    _cancelPendingDial();
    _attached = false;
  }

  @override
  Future<void> dispose() => close();

  // --- Android-only helpers (not part of the IPC vocabulary) ---

  /// VPN consent state: {granted, consentRequired}. When consent is
  /// required, call [requestVpnConsent] and wait for the
  /// event.vpnConsent result.
  Future<Map<String, dynamic>> vpnPrepare() async {
    final out =
        await _methods.invokeMethod<Map<Object?, Object?>>('vpn.prepare');
    return Map<String, dynamic>.from(out ?? {});
  }

  /// Launch the system VPN consent activity (no-op when granted).
  Future<void> requestVpnConsent() =>
      _methods.invokeMethod('vpn.requestConsent');

  Future<Map<Object?, Object?>> installInfo() async =>
      await _methods.invokeMapMethod<Object?, Object?>('android.install') ?? {};

  /// Installed launchable apps for the split-tunnel picker
  /// ([{packageName, label, icon}]). Only apps with
  /// a LAUNCHER entry, no QUERY_ALL_PACKAGES permission.
  Future<List<Map<String, dynamic>>> installedApps() async {
    final out = await _methods.invokeMethod('android.apps');
    if (out is List) {
      return [
        for (final e in out)
          if (e is Map) Map<String, dynamic>.from(e)
      ];
    }
    return const [];
  }

  /// Label + icon for one package ([{packageName, label, icon}]),
  /// or null when not installed/visible. Used by the split-tunnel
  /// picker to render friendly names/icons for manually added
  /// packages that the launchable-apps query did not return.
  Future<Map<String, dynamic>?> appInfo(String packageName) async {
    final out = await _methods
        .invokeMethod('android.appinfo', {'packageName': packageName});
    if (out is Map) return Map<String, dynamic>.from(out);
    return null;
  }

  /// Honest lockdown report from the engine (android.lockdown).
  Future<Map<String, dynamic>> lockdown() async {
    final out = await call('android.lockdown');
    if (out is Map) return Map<String, dynamic>.from(out);
    return const {};
  }

  /// Open the system VPN settings screen so the user can enable
  /// Always-on VPN + "Block connections without VPN" (OS-controlled
  /// lockdown — the app cannot toggle it programmatically).
  Future<void> openVpnSettings() => _methods.invokeMethod('system.vpnSettings');

  /// Explicit full-close: disconnect the VPN, stop the service, remove
  /// the task. This is the ONLY path that tears down the VPN on app
  /// exit — backgrounding or activity recreation never disconnects.
  Future<void> closeApp() => _methods.invokeMethod('app.close');

  /// App-private files directory (absolute path) — where the update
  /// downloader stages APKs under `updates/`.
  Future<String> appFilesDir() async {
    final out = await _methods.invokeMethod<String>('update.filesDir');
    return out ?? '';
  }

  /// Open an https URL in the system browser (release page fallback
  /// when a release carries no APK asset yet).
  Future<void> openUrl(String url) =>
      _methods.invokeMethod('system.openUrl', {'url': url});

  /// Hand a downloaded APK to the system installer. Returns true when
  /// the installer UI was launched; false when the user must first
  /// grant "install unknown apps" (system settings opened instead).
  Future<bool> installApk(String path, [String? expectedVersion]) async {
    final out = await _methods.invokeMethod<bool>('update.installApk', {
      'path': path,
      if (expectedVersion != null) 'expectedVersion': expectedVersion,
    });
    return out ?? false;
  }

  // --- Debug-prototype helpers ---

  /// Build/runtime identification (engine meta + package + device).
  Future<Map<String, dynamic>> debugInfo() async {
    final out = await _methods.invokeMethod('debug.info');
    if (out is Map) return Map<String, dynamic>.from(out);
    return const {};
  }

  /// Session + rolling debug-log paths (app-internal files/).
  Future<Map<String, dynamic>> debugLogPaths() async {
    final out = await _methods.invokeMethod('debug.logpath');
    if (out is Map) return Map<String, dynamic>.from(out);
    return const {};
  }

  /// Latest native session lines, oldest first.
  Future<List<Map<String, dynamic>>> debugRecent({int n = 500}) async {
    final out = await _methods.invokeMethod('debug.recent', {'n': n});
    if (out is List) {
      return [
        for (final e in out)
          if (e is Map) Map<String, dynamic>.from(e)
      ];
    }
    return const [];
  }

  /// Copies the session log to shared storage; returns display path.
  Future<String?> debugExport() async {
    final out = await _methods.invokeMethod('debug.export');
    if (out is Map) return (out['path'] as String?);
    return null;
  }
}
