import 'dart:async';
import 'dart:io';

import 'package:connective/models/server.dart';
import 'package:connective/l10n/app_localizations.dart';
import 'package:connective/models/stats.dart';
import 'package:connective/android_new/screens/dashboard_screen.dart';
import 'package:connective/android_new/screens/settings_screen.dart';
import 'package:connective/android_new/widgets/vpn_robot.dart';
import 'package:connective/services/android_bridge.dart';
import 'package:connective/services/android_update_service.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/services/debug_log_store.dart';
import 'package:connective/services/scheduled_backup.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/theme/connective_theme.dart';
import 'package:connective/widgets/app_identity.dart';
import 'package:connective/widgets/app_preferences.dart';
import 'package:connective/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Deterministic Android UI coverage. No daemon or network is needed: the
/// store is seeded through its normal event pipeline and the transport is a
/// fake, so the goldens only exercise layout and tokens.
class _FakeClient extends BackendClient {
  final _events = StreamController<Map<String, dynamic>>.broadcast();

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;
  @override
  bool get isConnected => true;
  @override
  Future<void> connect(String address) async {}
  @override
  Future<void> close() async {}
  @override
  Future<void> dispose() async => _events.close();

  final methods = <String>[];
  Map<String, dynamic>? testRequest;
  Map<String, dynamic>? connectRequest;
  String? imported;

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async {
    methods.add(method);
    if (method == 'servers.import') {
      imported = payload!['text'] as String;
      return {'added': 2, 'duplicates': 1, 'invalid': 1};
    }
    if (method == 'servers.test') testRequest = payload;
    if (method == 'connection.connect') connectRequest = payload;
    if (method == 'settings.update' && payload != null) return payload;
    return null;
  }
}

class _FakeBridge extends AndroidBridge {
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();

  @override
  Future<Map<String, dynamic>> vpnPrepare() async => {'granted': true};

  @override
  Future<void> requestVpnConsent() async {}

  @override
  Future<void> openVpnSettings() async {}

  @override
  Future<Map<String, dynamic>> debugInfo() async => {
        'versionName': '6.0.4',
        'flavor': 'debug',
        'gitCommit': 'test',
        'androidApi': 34,
        'abi': 'arm64-v8a',
        'libboxVersion': '1.14.1',
        'vpnPrepared': true,
        'engine': {'goVersion': 'go1.26', 'singBox': '1.14.1'},
      };
  @override
  Future<List<Map<String, dynamic>>> installedApps() async => [
        {
          'packageName': 'org.mozilla.firefox',
          'label': 'Firefox',
          'icon': 'AQI='
        },
        {'packageName': 'com.google.android.youtube', 'label': 'YouTube'},
      ];
  @override
  Future<Map<String, dynamic>?> appInfo(String packageName) async =>
      {'packageName': packageName, 'label': 'Example Reader'};
}

class _FakeUpdateService extends AndroidUpdateService {
  _FakeUpdateService({required super.bridge});
  var installCalls = 0;

  void offer(String version) {
    available =
        AndroidRelease(version: version, name: version, body: '', htmlUrl: '');
    notifyListeners();
  }

  @override
  Future<void> install() async {
    installCalls++;
  }
}

Server _server(
  String id,
  String remark, {
  String address = 'nl2.amirz.org',
  int latency = 42,
  String health = 'healthy',
  String protocol = 'vless',
}) =>
    Server.fromJson({
      'id': id,
      'name': address,
      'remark': remark,
      'subscriptionId': 'sub-1',
      'address': address,
      'port': 443,
      'protocol': protocol,
      'transport': 'ws',
      'security': 'tls',
      'health': health,
      'latencyMs': latency,
    });

AppStore _seededStore() {
  final store = AppStore();
  store.client = _FakeClient();
  // Hermetic seeds (bug48): host-derived state must never leak into
  // goldens — foreign-TUN banner reflects the dev host, stats chart
  // reflects wall-clock traffic.
  store.foreignTun = const [];
  store.stats = const TrafficStats();
  store.lastError = null;
  store.settings = store.settings.copyWith(
    routingMode: 'global',
    dnsMode: 'proxy-aware',
    killSwitch: true,
  );
  store.applyEvent({
    'type': 'event.subscriptions',
    'payload': [
      {
        'id': 'sub-1',
        'name': 'Germany Servers',
        'url': 'https://example.test/sub',
        'enabled': true,
        'serverCount': 2,
        'lastUpdate': DateTime.now()
            .subtract(const Duration(minutes: 12))
            .toIso8601String(),
      },
    ],
  });
  store.applyEvent({
    'type': 'event.servers',
    'payload': [
      {
        'id': 's1',
        'name': 'nl2.amirz.org',
        'remark': 'Netherlands-2 ⭐',
        'subscriptionId': 'sub-1',
        'address': 'nl2.amirz.org',
        'port': 443,
        'protocol': 'vless',
        'transport': 'ws',
        'security': 'tls',
        'health': 'healthy',
        'latencyMs': 42,
      },
      {
        'id': 's2',
        'name': 'de1.amirz.org',
        'remark': 'Germany-1 ♾',
        'subscriptionId': 'sub-1',
        'address': 'de1.amirz.org',
        'port': 443,
        'protocol': 'trojan',
        'transport': 'tcp',
        'security': 'tls',
        'health': 'degraded',
        'latencyMs': 220,
      },
      {
        'id': 's3',
        'name': 'jp1.amirz.org',
        'remark': 'Japan-3',
        'subscriptionId': 'sub-1',
        'address': 'jp1.amirz.org',
        'port': 443,
        'protocol': 'vmess',
        'transport': 'tcp',
        'security': 'tls',
        'health': 'unhealthy',
        'latencyMs': 640,
      },
    ],
  });
  store.applyEvent({
    'type': 'event.stats',
    'payload': {
      'connected': false,
      'upRate': 0,
      'downRate': 0,
      'upTotal': 0,
      'downTotal': 0,
      'durationMs': 0,
    },
  });
  final now = DateTime.now();
  store.logs = [
    LogEntry(
      at: now.subtract(const Duration(seconds: 3)),
      level: 1,
      message: 'connected via Netherlands-2 ⭐',
    ),
    LogEntry(
      at: now.subtract(const Duration(seconds: 2)),
      level: 2,
      message: 'health probe failed: timeout',
    ),
    LogEntry(
      at: now.subtract(const Duration(seconds: 1)),
      level: 3,
      message: 'connect failed: permission denied',
    ),
  ];
  return store;
}

AppStore _groupedStore() {
  final store = _seededStore();
  store.applyEvent({
    'type': 'event.subscriptions',
    'payload': [
      {
        'id': 'sub-1',
        'name': 'Abbas Sub',
        'traffic': {'hasLimit': true, 'download': 1e9, 'total': 5e9},
      },
      {'id': 'sub-2', 'name': 'Mamad Sub'},
    ],
  });
  store.servers = [
    ...store.servers,
    _server('info', '28 Days - 18.29GB'),
    _server('s4', 'Paris').copyWith(subscriptionId: 'sub-2'),
    _server('s5', 'Madrid').copyWith(subscriptionId: 'sub-2'),
    _server('s6', 'Manual node').copyWith(subscriptionId: ''),
  ];
  return store;
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _stopTimers(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 3));
}

Widget _pageWrap(Widget child) => MaterialApp(
      theme: ConnectiveTheme.buildLightTheme(),
      home: Scaffold(body: child),
    );

void main() {
  setUpAll(() {
    // Ported screens use google_fonts; tests must never fetch.
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  testWidgets('Shared configuration waits for unlock and explicit import',
      (tester) async {
    final store = _seededStore();
    addTearDown(store.dispose);
    final bridge = _FakeBridge();
    const channel = MethodChannel('connective/actions');
    var requests = 0;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'take') return null;
      requests++;
      return 'share:https://example.invalid/test';
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Widget page(bool locked) => _pageWrap(AppLockScope(
        locked: locked, child: DashboardScreen(store: store, bridge: bridge)));
    await tester.pumpWidget(page(true));
    await _settle(tester);
    expect(requests, 0);
    await tester.pumpWidget(page(false));
    await _settle(tester);
    expect(requests, 1);
    expect(find.text('Import shared configuration'), findsOneWidget);
    expect(find.text('https://example.invalid/test'), findsOneWidget);
    expect((store.client as _FakeClient).methods,
        isNot(contains('subscriptions.add')));
    await _stopTimers(tester);
  });

  testWidgets('Dashboard headline, empty state and dial tap', (tester) async {
    final bridge = _FakeBridge();
    final store = _seededStore();
    final fake = store.client as _FakeClient;

    Future<void> pumpDash() async {
      await tester.pumpWidget(_pageWrap(
        DashboardScreen(store: store, bridge: bridge),
      ));
      await _settle(tester);
    }

    // Manual-only, disconnected: status pill + headline, and no
    // AUTO pill exists to tap.
    store.selectedServerId = 's1';
    store.connectionState = 'disconnected';
    await pumpDash();
    expect(find.text('Disconnected'), findsWidgets);
    expect(find.text('AUTO'), findsNothing);
    expect(find.textContaining('Netherlands-2'), findsWidgets);
    expect(find.text('No server'), findsNothing);

    // No servers: headline falls back, panel shows the empty guide.
    store.servers = const [];
    await pumpDash();
    expect(find.text('No server'), findsWidgets);
    expect(find.textContaining('No servers yet'), findsOneWidget);

    // Dial tap drives the real connect call through the fake client.
    store.servers = [_server('s1', 'Netherlands-2 ⭐')];
    await pumpDash();
    fake.methods.clear();
    await tester.tap(find.byType(VpnRobot));
    await _settle(tester);
    expect(fake.methods, contains('connection.connect'));

    await _stopTimers(tester);
    store.dispose();
  });

  testWidgets('Tapping a failed-test Android row connects without retesting',
      (tester) async {
    final store = _seededStore()..connectionState = 'disconnected';
    addTearDown(store.dispose);
    final fake = store.client as _FakeClient;
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge()),
    ));
    await _settle(tester);
    final row = find.text('Japan-3');
    expect(find.text('Test failed'), findsOneWidget);
    await tester.ensureVisible(row);
    await tester.tap(row);
    await _settle(tester);
    expect(fake.connectRequest?['serverId'], 's3');
    expect(fake.testRequest, isNull);
    expect(find.text('Test failed'), findsOneWidget);
    store.applyEvent({
      'type': 'event.state',
      'payload': {'to': 'connected', 'server': 's3'},
    });
    await _settle(tester);
    expect(find.text('Test failed'), findsNothing);
    expect(find.byIcon(Icons.check_circle_outlined), findsOneWidget);
    await _stopTimers(tester);
  });

  testWidgets(
      'Server tests target one row or the batch and ignore late results',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    addTearDown(tester.view.reset);
    final store = _seededStore();
    final fake = store.client as _FakeClient;
    store.selectedServerId = 's2';
    store.connectionState = 'disconnected';
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge()),
    ));
    await _settle(tester);

    await tester.tap(find.byIcon(Icons.more_vert).first);
    await _settle(tester);
    await tester.tap(find.text('Download speed test'));
    await _settle(tester);
    final download = fake.testRequest!;
    expect(download['mode'], 'download');
    expect(download['serverIds'], ['s1']);
    expect(store.selectedServerId, 's2');
    expect(find.text('Downloading…'), findsOneWidget);
    store.applyEvent({
      'type': 'event.health',
      'payload': {
        'runId': download['runId'],
        'serverId': 's1',
        'downloadBps': 1250000,
      },
    });
    await _settle(tester);
    expect(find.text('↓ 1.25 MB/s'), findsOneWidget);
    expect(store.servers.first.latencyMs, 42);

    await tester.tap(find.byIcon(Icons.speed));
    await _settle(tester);
    await tester.tap(find.text('Real delay test'));
    await _settle(tester);
    final delay = fake.testRequest!;
    expect(delay['mode'], 'delay');
    expect(delay['serverIds'], ['s1', 's2', 's3']);
    store.applyEvent({
      'type': 'event.testsDone',
      'payload': {'runId': download['runId']},
    });
    expect(store.testingServers, hasLength(3));
    await tester.tap(find.byTooltip('Stop tests'));
    await _settle(tester);
    expect(fake.methods.last, 'servers.cancelTest');
    expect(store.testingServers, isEmpty);
    store.applyEvent({
      'type': 'event.health',
      'payload': {
        'runId': delay['runId'],
        'serverId': 's1',
        'latencyMs': -1,
        'health': 'unhealthy',
      },
    });
    expect(store.servers.first.latencyMs, 42);
    expect(store.servers.first.downloadBps, 1250000);
    await _stopTimers(tester);
    store.dispose();
  });

  testWidgets('Dashboard dial RING tap connects; store errors toast',
      (tester) async {
    final store = _seededStore();
    final fake = store.client as _FakeClient;
    store.selectedServerId = 's1';
    store.connectionState = 'disconnected';
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge()),
    ));
    await _settle(tester);

    // Tap the dial ring well outside the 128px robot: the whole
    // 176px dial must be tappable, not only the robot in the center.
    final robotCenter = tester.getCenter(find.byType(VpnRobot));
    fake.methods.clear();
    await tester.tapAt(robotCenter + const Offset(0, -80));
    await _settle(tester);
    expect(fake.methods, contains('connection.connect'),
        reason: 'ring tap must drive connect like the robot tap');

    // A store error (e.g. failed connect) must surface visibly as a
    // toast instead of failing silently.
    store.lastError = 'boom-toast-visible';
    store.applyEvent({'type': 'event.servers', 'payload': const []});
    await tester.pump();
    expect(find.text('boom-toast-visible'), findsOneWidget);
    await _settle(tester);
    await tester.tap(find.byType(CloseButton));
    await tester.pump();
    expect(find.text('boom-toast-visible'), findsNothing);
    expect(store.lastError, isNull);

    await _stopTimers(tester);
    store.dispose();
  });

  testWidgets('Dashboard shows update banner with direct Install',
      (tester) async {
    final store = _seededStore();
    final svc = _FakeUpdateService(bridge: _FakeBridge());
    store.connectionState = 'disconnected';
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge(), updateService: svc),
    ));
    await _settle(tester);
    expect(find.textContaining('Update available'), findsNothing);

    // Auto-check found a release: banner appears on the dashboard
    // itself (not only inside the Updates screen).
    svc.offer('6.1.0');
    await tester.pump();
    expect(find.textContaining('Update available'), findsOneWidget);
    expect(find.textContaining('6.1.0'), findsWidgets);

    await tester.tap(find.text('Install'));
    await _settle(tester);
    expect(svc.installCalls, 1);
    await tester.tap(find.byKey(const Key('dismiss-android-update')));
    await tester.pump();
    svc.offer('6.1.0');
    await tester.pump();
    expect(find.textContaining('Update available'), findsNothing);
    svc.offer('6.1.1');
    await tester.pump();
    expect(find.textContaining('6.1.1'), findsOneWidget);
    expect(svc.installCalls, 1);

    await _stopTimers(tester);
    svc.dispose();
    store.dispose();
  });

  testWidgets('menu and import sheet dismiss without activating the dial',
      (tester) async {
    final store = _seededStore();
    addTearDown(store.dispose);
    await tester.pumpWidget(
        _pageWrap(DashboardScreen(store: store, bridge: _FakeBridge())));
    await _settle(tester);
    final fake = store.client as _FakeClient;
    fake.methods.clear();
    await tester.tap(find.byIcon(Icons.settings));
    await _settle(tester);
    expect(find.text('Routing & Settings'), findsOneWidget);
    await tester
        .tapAt(tester.getCenter(find.byType(VpnRobot)) + const Offset(60, 0));
    await _settle(tester);
    expect(find.text('Routing & Settings'), findsNothing);
    expect(fake.methods, isEmpty);
    await tester.tap(find.byIcon(Icons.add).first);
    await _settle(tester);
    await tester.tap(find.text('Subscription URL'));
    await _settle(tester);
    expect(find.byIcon(Icons.close), findsWidgets);
    await tester.tapAt(const Offset(8, 8));
    await _settle(tester);
    expect(find.byIcon(Icons.close), findsNothing);
    expect(fake.methods, isEmpty);
    await _stopTimers(tester);
  });

  testWidgets('Dashboard rows use the subscription remark', (tester) async {
    final store = _seededStore();
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge()),
    ));
    await _settle(tester);

    expect(find.textContaining('Netherlands-2'), findsWidgets);
    expect(find.text('Germany-1 ♾'), findsOneWidget);
    expect(find.text('Japan-3'), findsOneWidget);

    await _stopTimers(tester);
    store.dispose();
  });

  testWidgets('Narrow Android subscription rows expand independently',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 720);
    addTearDown(tester.view.reset);
    final store = _groupedStore();
    addTearDown(store.dispose);
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge()),
    ));
    await _settle(tester);
    expect(find.text('Subscriptions'), findsOneWidget);
    expect(find.text('Abbas Sub'), findsOneWidget);
    expect(find.text('Mamad Sub'), findsOneWidget);
    expect(find.text('Manual Servers'), findsOneWidget);
    expect(find.text('Manual node'), findsNothing);
    expect(find.byIcon(Icons.speed), findsNWidgets(2));
    expect(find.text('Japan-3'), findsNothing);
    expect(find.text('Paris'), findsNothing);

    Future<void> toggle(String id) async {
      final button = find.byKey(Key('sub-toggle-$id'));
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
      await _settle(tester);
    }

    await toggle('sub-1');
    expect(find.text('1 GB / 5 GB'), findsOneWidget);
    expect(find.text('Japan-3'), findsOneWidget);
    expect(find.text('28 Days - 18.29GB'), findsNothing);
    await toggle('sub-2');
    expect(find.text('Japan-3'), findsOneWidget);
    expect(find.text('Paris'), findsOneWidget);
    await toggle('sub-1');
    expect(find.text('Japan-3'), findsNothing);
    expect(find.text('Paris'), findsOneWidget);
    final search = find.byType(TextField);
    await tester.enterText(search, 'jApAn');
    await _settle(tester);
    expect(find.text('Japan-3'), findsOneWidget);
    expect(find.text('Mamad Sub'), findsNothing);
    await tester.tap(find.byKey(const Key('manual-servers-tab')));
    await _settle(tester);
    expect(find.text('Japan-3'), findsNothing);
    expect(find.text('Mamad Sub'), findsNothing);
    expect(find.text('Manual node'), findsOneWidget);
    expect(find.byKey(const Key('manual-add')), findsOneWidget);
    await tester.enterText(search, 'Paris');
    await _settle(tester);
    expect(find.text('No search results'), findsOneWidget);
    await tester.tap(find.byKey(const Key('subscriptions-tab')));
    await _settle(tester);
    expect(find.text('Japan-3'), findsNothing);
    expect(find.text('Paris'), findsOneWidget);
    expect(find.text('Manual node'), findsNothing);
    expect(find.byKey(const Key('manual-add')), findsNothing);
    await _stopTimers(tester);
  });

  testWidgets('Android manual clipboard import and tests preserve selection',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 720);
    addTearDown(tester.view.reset);
    final store = _groupedStore()..selectedServerId = 's2';
    addTearDown(store.dispose);
    final fake = store.client as _FakeClient;
    const links = 'trojan://a@one.test:443\ntrojan://b@two.test:443\n'
        'trojan://a@one.test:443\ninvalid';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': links};
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge()),
    ));
    await _settle(tester);
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
      await _settle(tester);
    }

    await tap(find.byKey(const Key('manual-servers-tab')));
    await tap(find.byKey(const Key('manual-test-all')));
    await tap(find.text('Real delay test'));
    expect(fake.testRequest?['serverIds'], ['s6']);
    await tap(find.byTooltip('Stop tests'));
    await tap(find.byKey(const Key('manual-add')));
    expect(find.text('Write/paste manually'), findsOneWidget);
    await tap(find.text('Add from clipboard'));
    expect(fake.imported, links);
    expect(
        find.text('Added 2 servers · Duplicates skipped: 1 · Invalid links: 1'),
        findsOneWidget);
    expect(fake.methods.where((m) => m == 'servers.import'), hasLength(1));
    expect(fake.methods, isNot(contains('servers.select')));
    expect(fake.connectRequest, isNull);
    expect(store.selectedServerId, 's2');
    await _stopTimers(tester);
  });

  testWidgets('Android tests a whole subscription when collapsed or searched',
      (tester) async {
    final store = _groupedStore();
    addTearDown(store.dispose);
    final fake = store.client as _FakeClient;
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge()),
    ));
    await _settle(tester);

    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
      await _settle(tester);
    }

    final second = find.byKey(const Key('sub-test-sub-2'));
    await tap(second);
    await tap(find.text('Download speed test'));
    expect(fake.testRequest?['mode'], 'download');
    expect(fake.testRequest?['serverIds'], ['s4', 's5']);
    expect(find.text('Paris'), findsNothing);
    expect(find.byTooltip('Stop tests'), findsOneWidget);
    expect(find.descendant(of: second, matching: find.byTooltip('Stop tests')),
        findsOneWidget);
    await tap(find.byTooltip('Stop tests'));
    expect(fake.methods, contains('servers.cancelTest'));

    await tester.enterText(find.byType(TextField), 'Japan');
    await _settle(tester);
    expect(find.text('Germany-1 ♾'), findsNothing);
    await tap(find.byKey(const Key('sub-test-sub-1')));
    await tap(find.text('Real delay test'));
    expect(fake.testRequest?['mode'], 'delay');
    expect(fake.testRequest?['serverIds'], ['s1', 's2', 's3']);
    expect(fake.connectRequest, isNull);
    await _stopTimers(tester);
  });

  testWidgets('Dashboard empty state guides to add a subscription',
      (tester) async {
    final store = AppStore();
    store.client = _FakeClient();
    await tester.pumpWidget(_pageWrap(
      DashboardScreen(store: store, bridge: _FakeBridge()),
    ));
    await _settle(tester);

    expect(find.text('Subscriptions'), findsOneWidget);
    expect(
      find.textContaining('No servers yet — add a subscription'),
      findsOneWidget,
    );

    await _stopTimers(tester);
    store.dispose();
  });

  test('scheduled backups reject simultaneous edits and unverified credentials',
      () async {
    final store = AppStore();
    addTearDown(store.dispose);
    store.insights.set('backupDays', '7');
    final gate = Completer<String>();
    final calls = <String>[];
    final service = ScheduledBackup(credentials: (op, [value]) async {
      calls.add(op);
      if (op == 'store') return gate.future;
      return '';
    });
    final first = service.configure(store, 1, 'not a real password');
    await expectLater(service.configure(store, 0), throwsStateError);
    gate.complete('');
    await expectLater(first, throwsStateError);
    expect(calls, ['store', 'lookup', 'clear']);
    expect(store.insights.value('backupDays'), isEmpty);
    expect(store.insights.flag('backupFailed'), isTrue);
    await service.configure(store, 0);
    expect(store.insights.flag('backupFailed'), isFalse);
  });

  testWidgets('subscription refresh queues only changed server groups',
      (tester) async {
    final store = _groupedStore();
    addTearDown(store.dispose);
    store.insights.set('testOnRefresh', true);
    store.network = 'mobile';
    final client = store.client as _FakeClient;
    final event = {
      'type': 'event.subscriptions',
      'payload': [
        {
          'id': 'sub-1',
          'lastUpdate': '2026-02-20T15:00:00Z',
          'lastError': 'failed'
        },
        {'id': 'sub-2', 'lastUpdate': '2026-02-20T15:00:00Z'},
      ]
    };
    store.applyEvent(event);
    store.applyEvent(event);
    await tester.pump(const Duration(seconds: 1));
    expect(client.testRequest?['serverIds'], ['s4', 's5']);
    expect(client.testRequest?['cellular'], true);
    expect(client.methods.where((m) => m == 'servers.test'), hasLength(1));
    expect(client.methods, isNot(contains('connection.connect')));
  });

  testWidgets('narrow settings search, profiles and section reset',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(340, 650);
    addTearDown(tester.view.reset);
    final store = AppStore()..client = _FakeClient();
    store.settings = store.settings.patch({
      'retryLimit': 4,
      'testRetries': 3,
      'downloadUrl': 'https://tests.invalid/private'
    });
    await tester.pumpWidget(
        _pageWrap(SettingsScreen(store: store, bridge: _FakeBridge())));
    await _settle(tester);
    Future<void> tap(String label) async {
      final target = find.text(label).last;
      await tester.ensureVisible(target);
      await _settle(tester);
      await tester.tap(target);
      await _settle(tester);
    }

    Future<void> search(String value) async {
      await tester.enterText(find.byType(TextField).first, value);
      await _settle(tester);
    }

    await search('quad9');
    expect(find.textContaining('Remote DNS'), findsOneWidget);
    expect(find.text('Mobile'), findsNothing);
    await search('configuration profiles');
    await tap('Configuration profiles');
    await tap('Save current settings…');
    await tester.enterText(find.byType(TextField).last, 'Travel');
    await tap('Save');
    final profile = store.insights.group('configurations')['Travel'] as Map;
    expect(profile['retryLimit'], 4);
    expect(profile.containsKey('downloadUrl'), isFalse);
    await search('');
    await tap('Connection');
    await tap('Reset section');
    await tap('Confirm');
    expect(store.settings.option('retryLimit'), 0);
    expect(store.settings.option('testRetries'), 3);
    await search('configuration profiles');
    await tap('Configuration profiles');
    await tap('Travel');
    await tap('Apply profile');
    expect(store.settings.option('retryLimit'), 4);
    expect(tester.takeException(), isNull);
    await _stopTimers(tester);
    store.dispose();
  });

  testWidgets('MTU typing saves valid values only; presets save too',
      (tester) async {
    final store = AppStore();
    store.client = _FakeClient();
    final bridge = _FakeBridge();
    await tester.pumpWidget(_pageWrap(
      SettingsScreen(store: store, bridge: bridge),
    ));
    await _settle(tester);

    await tester.tap(find.text('DNS & networking'));
    await _settle(tester);
    await tester.scrollUntilVisible(
      find.text('MTU'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await _settle(tester);
    final field = find.byKey(const Key('android-mtu'));

    await tester.tap(find.byTooltip('Help with MTU'));
    await _settle(tester);
    expect(find.textContaining('Start with 1500'), findsOneWidget);
    expect(find.text('5000'), findsOneWidget);
    expect(find.textContaining('8000'), findsOneWidget);
    await tester.tap(find.byType(CloseButton));
    await _settle(tester);
    expect((store.client as _FakeClient).methods,
        isNot(contains('settings.update')));

    // Out-of-range typing never reaches the store.
    await tester.enterText(field, '9001');
    await _settle(tester);
    expect(store.settings.mtu, 1500); // current default (was 9000)

    // Valid typing saves (preset highlight does not move, by design).
    await tester.enterText(field, '1420');
    await _settle(tester);
    expect(store.settings.mtu, 1420);

    // Preset tap saves + fills the field.
    await tester.tap(find.text('1280'));
    await _settle(tester);
    expect(store.settings.mtu, 1280);

    await tester.enterText(field, '5000');
    await tester.tap(find.text('1500'));
    await _settle(tester);
    expect(store.settings.mtu, 1500);
    expect(tester.widget<TextField>(field).controller!.text, '1500');

    await _stopTimers(tester);
    store.dispose();
  });

  testWidgets(
      'Persian MTU help scrolls to large packet examples on a narrow phone',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    final store = AppStore()..client = _FakeClient();
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('fa'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      theme: ConnectiveTheme.buildDarkTheme()
          .copyWith(platform: TargetPlatform.android),
      home: Scaffold(body: SettingsScreen(store: store, bridge: _FakeBridge())),
    ));
    await _settle(tester);
    await tester.enterText(find.byType(TextField).first, 'مهلت اتصال');
    await _settle(tester);
    expect(find.text('مهلت اتصال'), findsNWidgets(2));
    expect(find.text('DNS و شبکه'), findsNothing);
    await tester.enterText(find.byType(TextField).first, '');
    await _settle(tester);
    await tester.tap(find.text('DNS و شبکه'));
    await _settle(tester);
    final help = find.byTooltip('راهنمای MTU');
    await tester.scrollUntilVisible(help, 250,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(help);
    await _settle(tester);
    final title = find.text('پیشنهاد ما');
    expect(Directionality.of(tester.element(title)), TextDirection.rtl);
    expect(find.textContaining('با 1500 شروع کنید'), findsOneWidget);
    final large = find.text('8000–9000');
    await tester.ensureVisible(large);
    await tester.pump();
    expect(large.hitTestable(), findsOneWidget);
    await tester.tap(find.byType(CloseButton));
    await _settle(tester);
    expect(find.byType(Dialog), findsNothing);
    await _stopTimers(tester);
    store.dispose();
  });

  testWidgets(
      'phone appearance preview can be cancelled or saved across launches',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 740);
    addTearDown(tester.view.reset);
    final store = _seededStore();
    await store.insights.load();
    await tester.pumpWidget(MaterialApp(
        theme: ConnectiveTheme.buildDarkTheme(),
        home: Scaffold(
            body: DashboardScreen(store: store, bridge: _FakeBridge()))));
    await _settle(tester);
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.tap(target);
      await _settle(tester);
    }

    await tap(find.byIcon(Icons.settings).first);
    await tap(find.text('Customize'));
    await tap(find.byTooltip('rose'));
    await tap(find.text('Cancel'));
    expect(store.insights.value('accent'), isEmpty);
    await tap(find.byIcon(Icons.settings).first);
    await tap(find.text('Customize'));
    await tap(find.byTooltip('teal'));
    await tap(find.text('Shield'));
    await tap(find.text('Compact'));
    await tap(find.text('Show traffic and time'));
    await tap(find.text('Save'));
    final fresh = AppStore();
    await fresh.insights.load();
    expect(fresh.insights.dial, 'shield');
    expect(fresh.insights.value('accent'), 'teal');
    expect(fresh.insights.serverPadding(12), lessThan(12));
    expect(fresh.insights.flag('hideTraffic'), isTrue);
    await _stopTimers(tester);
    store.dispose();
    fresh.dispose();
  });

  testWidgets('Android split tunneling toggles bypass packages',
      (tester) async {
    final store = AppStore();
    store.client = _FakeClient();
    final bridge = _FakeBridge();
    await tester.pumpWidget(_pageWrap(
      SettingsScreen(store: store, bridge: bridge),
    ));
    await _settle(tester);

    // Selecting Bypass opens the installed-apps picker (bridge data).
    await tester.scrollUntilVisible(
      find.text('Bypass VPN for these apps'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    // scrollUntilVisible parks the row at the very top, under the
    // sticky header; nudge the list back down so the tap lands.
    await tester.drag(find.byType(Scrollable).first, const Offset(0, 160));
    await _settle(tester);
    await tester.tap(find.text('Bypass VPN for these apps'));
    await _settle(tester);
    expect(store.settings.splitMode, 'bypass');
    expect(find.text('Firefox'), findsOneWidget);
    expect(
        tester.widgetList<AppLogo>(find.byType(AppLogo)).first.bytes, [1, 2]);
    final search = find.widgetWithText(TextField, 'Search installed apps');
    await tester.enterText(search, 'org.mozilla');
    await tester.pump();
    expect(find.text('YouTube'), findsNothing);
    expect(find.text('org.mozilla.firefox'), findsOneWidget);
    await tester.enterText(search, '');
    await tester.pump();

    // Tapping a row toggles membership in splitApps. `.last` targets
    // the picker row (the summary bar behind the sheet lists the
    // same name once selected).
    await tester.tap(find.text('Firefox').last);
    await _settle(tester);
    expect(store.settings.splitApps, contains('org.mozilla.firefox'));
    await tester.tap(find.text('Firefox').last);
    await _settle(tester);
    expect(store.settings.splitApps, isNot(contains('org.mozilla.firefox')));

    // Manual add validates package names inline.
    final addField = find.byKey(const Key('android-new-split-add-field'));
    await tester.enterText(addField, 'not a package');
    await tester.tap(find.text('Add'));
    await _settle(tester);
    expect(
        find.textContaining('Enter an Android package name'), findsOneWidget);
    await tester.enterText(addField, 'com.example.app');
    await tester.tap(find.text('Add'));
    await _settle(tester);
    expect(store.settings.splitApps, contains('com.example.app'));
    expect(find.text('Example Reader'), findsWidgets);

    await _stopTimers(tester);
    store.dispose();
  });

  for (final dark in [false, true]) {
    testWidgets('Android goldens ${dark ? 'dark' : 'light'}', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      tester.binding.platformDispatcher.platformBrightnessTestValue =
          dark ? Brightness.dark : Brightness.light;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.binding.platformDispatcher.clearPlatformBrightnessTestValue();
      });
      // Updates auto-check must not hit the network in goldens: seed a
      // fresh last-checked stamp so the screen opens quiet.
      SharedPreferences.setMockInitialValues({
        'android_update_lastcheck_ms': DateTime.now().millisecondsSinceEpoch,
      });

      final bridge = _FakeBridge();
      final store = _seededStore();
      final debug = DebugLogStore(bridge: bridge, store: store);
      await tester.pumpWidget(RepaintBoundary(
        key: const Key('android-design-root'),
        child: ConnectiveAndroidApp(
          store: store,
          bridge: bridge,
          debug: debug,
        ),
      ));
      await _settle(tester);

      final suffix = dark ? 'dark' : 'light';
      Future<void> shot(String name) => expectLater(
            find.byKey(const Key('android-design-root')),
            matchesGoldenFile('goldens/android/$name-$suffix.png'),
          );

      // Dashboard (route '/').
      await shot('dashboard');

      // Gear popover -> Routing & Settings (route '/settings').
      await tester.tap(find.byIcon(Icons.settings).first);
      await _settle(tester);
      await tester.tap(find.text('Routing & Settings'));
      await _settle(tester);
      await shot('settings');

      // Settings scrolled to Diagnostics & Logs (the logs surface).
      // Scope the scrollable: the dashboard route underneath has one too.
      await tester.scrollUntilVisible(
        find.text('DIAGNOSTICS & LOGS'),
        300,
        scrollable: find
            .descendant(
              of: find.byType(SettingsScreen),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await _settle(tester);
      await shot('logs');

      // Back to dashboard, gear popover -> Updates (route '/updates').
      await tester.tap(find.bySemanticsLabel('Back to dashboard'));
      await _settle(tester);
      await tester.tap(find.byIcon(Icons.settings).first);
      await _settle(tester);
      await tester.tap(find.text('Updates'));
      await _settle(tester);
      await shot('updates');

      await _stopTimers(tester);
      store.dispose();
      // Linux-rendered pixel references; font rasterization differs
      // per OS (same skip as the desktop goldens in golden_test.dart).
    }, skip: Platform.isWindows);
  }
}
