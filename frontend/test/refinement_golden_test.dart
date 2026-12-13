import 'dart:async';
import 'dart:io' show Platform;

import 'package:connective/models/server.dart';
import 'package:connective/models/stats.dart';
import 'package:connective/models/subscription.dart';
import 'package:connective/models/update.dart';
import 'package:connective/pages/dashboard_page.dart';
import 'package:connective/pages/routing_page.dart';
import 'package:connective/pages/settings_page.dart';
import 'package:connective/stitch/live_state.dart';
import 'package:connective/stitch/pages/logs_page.dart' as stitch_logs;
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/theme/connective_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Hermetic visual-refinement goldens (no backend lab): a fake client
/// boots the store, then public state is seeded with the shapes the
/// refinement pass cares about — flag-emoji names (drawn as bundled
/// flags in the stitch rows), ⭐ markers, a Persian-containing name, an
/// offline row, an info entry (excluded from stitch rows), and repeated
/// log lines. The stitch pages are dark-only by design, so page goldens
/// are dark at 1280x800, plus the 1180px minimum-window dashboard.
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
  Future<void> dispose() async {}

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async {
    return null;
  }
}

const _usServer = Server(
  id: 's1',
  name: '\u{1F1FA}\u{1F1F8} United States-1',
  address: 'us1.example.invalid',
  port: 443,
  protocol: 'vless',
  transport: 'ws',
  security: 'tls',
  country: 'US',
  latencyMs: 42,
  health: 'healthy',
  subscriptionId: 'sub1',
);

const _persianServer = Server(
  id: 's2',
  name: 'Germany-2 (\u0627\u06CC\u0631\u0627\u0646\u0633\u0644 '
      '\u062C\u062F\u06CC\u062F)',
  address: 'de2.example.invalid',
  port: 443,
  protocol: 'vless',
  transport: 'tcp',
  security: 'tls',
  country: 'DE',
  latencyMs: 187,
  health: 'degraded',
  subscriptionId: 'sub1',
  favorite: true,
);

const _offlineServer = Server(
  id: 's3',
  name: '\u2B50 Turkey-3',
  address: 'tr3.example.invalid',
  port: 443,
  protocol: 'trojan',
  transport: 'tcp',
  security: 'tls',
  country: 'TR',
  latencyMs: -1,
  health: 'unhealthy',
  subscriptionId: 'sub1',
);

const _infoEntry = Server(
  id: 's4',
  name: '25 Days - 17.77GB',
  address: 'info.example.invalid',
  port: 443,
  protocol: 'vless',
  subscriptionId: 'sub1',
);

void main() {
  late AppStore store;

  setUp(() async {
    store = AppStore();
    store.client = _FakeClient();
    await store.boot('fake-sock');
    store.lastError = null;
    store.updateState = UpdateStates.idle;
    store.updateInfo = null;
    store.foreignTun = const [];
    store.subscriptions = [
      Subscription(
        id: 'sub1',
        name: 'Example VPN',
        url: 'https://example.invalid/sub',
        traffic: TrafficInfo(
          upload: 1000000000,
          download: 4200000000,
          total: 100000000000,
          hasLimit: true,
          expire: DateTime(2027, 1, 15),
          hasExp: true,
        ),
        serverCount: 4,
      ),
    ];
    store.servers = const [
      _usServer,
      _persianServer,
      _offlineServer,
      _infoEntry
    ];
    store.stats = const TrafficStats(
      connected: true,
      downRate: 48200,
      upRate: 12400,
      downTotal: 3100000000,
      upTotal: 620000000,
      durationMs: 3661000,
    );
    store.logs = [
      LogEntry(
          at: DateTime(2026, 12, 10, 9, 0, 0),
          level: 1,
          message: 'daemon started'),
      LogEntry(
          at: DateTime(2026, 12, 10, 9, 0, 1),
          level: 2,
          message: 'health check slow'),
      LogEntry(
          at: DateTime(2026, 12, 10, 9, 0, 2),
          level: 2,
          message: 'health check slow'),
      LogEntry(
          at: DateTime(2026, 12, 10, 9, 0, 3),
          level: 3,
          message: 'connect failed: timeout'),
      LogEntry(
          at: DateTime(2026, 12, 10, 9, 0, 4),
          level: 1,
          message: 'connected to \u{1F1FA}\u{1F1F8} United States-1 \u2B50'),
    ];
  });

  tearDown(() => store.dispose());

  Future<void> pumpGolden(
    WidgetTester tester,
    String name,
    Widget page, {
    required bool dark,
    double width = 1280,
    double height = 800,
    bool scrollServersIntoView = false,
    bool seedChartHistory = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, height);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('refinement-root'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: dark
              ? ConnectiveTheme.buildDarkTheme()
              : ConnectiveTheme.buildLightTheme(),
          home: Scaffold(body: page),
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    if (seedChartHistory) {
      // The dashboard samples on stats-object identity; feed a short
      // KB/s history so the autoscaled chart draws (a single seeded
      // point would paint an empty plot).
      const rates = <(int, int)>[
        (30000, 8000),
        (62000, 15000),
        (45000, 20000),
        (88000, 9000),
      ];
      for (var ri = 0; ri < rates.length; ri++) {
        final (down, up) = rates[ri];
        // Sample timestamps are wall-clock (DateTime.now is real time
        // under tester.pump), so wait real seconds between samples:
        // the axis labels then always land in distinct seconds and
        // the dedup path is deterministic.
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1050)));
        store.stats = TrafficStats(
          connected: true,
          downRate: down,
          upRate: up,
          downTotal: 3100000000,
          upTotal: 620000000,
          // Distinct duration per sample: the live adapter dedupes by
          // durationMs, and chart labels derive from these offsets.
          durationMs: 3661000 + (ri + 1) * 1000,
        );
        store.notifyListeners();
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 300));
    }
    if (scrollServersIntoView) {
      // Repeated drags: a single fling can undershoot the row we want
      // framed; the scroll clamps at the bottom either way.
      for (var i = 0; i < 4; i++) {
        await tester.drag(
            find.byKey(const Key('dash-scroll')), const Offset(0, -300));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }
    expect(tester.takeException(), isNull, reason: name);
    await expectLater(
      find.byKey(const Key('refinement-root')),
      matchesGoldenFile('goldens/refinement/$name.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
  }

  // Pixel references are Linux-rendered (see design_system_test.dart).
  void golden(String description, Future<void> Function(WidgetTester) body) =>
      testWidgets(description, body, skip: Platform.isWindows);

  // Stitch pages ship dark-only (fixed C tokens); light variants of
  // the same pixels would add no signal.
  for (final dark in [true]) {
    final mode = dark ? 'dark' : 'light';

    golden('dashboard connected $mode 1280x800', (tester) async {
      store.connectionState = 'connected';
      store.activeServerId = 's1';
      store.selectedServerId = 's1';
      await pumpGolden(
          tester, 'dashboard-connected-$mode', DashboardPage(store: store),
          dark: dark, seedChartHistory: true);
    });

    golden('dashboard selected/offline/persian $mode 1280x800', (tester) async {
      store.connectionState = 'disconnected';
      store.selectedServerId = 's2';
      await pumpGolden(
        tester,
        'dashboard-servers-$mode',
        DashboardPage(store: store),
        dark: dark,
        scrollServersIntoView: true,
      );
    });

    golden('routing $mode 1280x800', (tester) async {
      await pumpGolden(tester, 'routing-$mode', RoutingPage(store: store),
          dark: dark);
    });

    golden('settings $mode 1280x800', (tester) async {
      await pumpGolden(tester, 'settings-$mode', SettingsPage(store: store),
          dark: dark);
    });

    golden('logs $mode 1280x800', (tester) async {
      await pumpGolden(
          tester,
          'logs-$mode',
          stitch_logs.LogsPage(
              state: StitchLiveState(store), onNavigate: (_) {}),
          dark: dark);
    });
  }

  golden('dashboard servers dark at minimum width 1180', (tester) async {
    store.connectionState = 'disconnected';
    store.selectedServerId = 's2';
    await pumpGolden(
      tester,
      'dashboard-servers-dark-1180',
      DashboardPage(store: store),
      dark: true,
      width: 1180,
      height: 800,
      scrollServersIntoView: true,
    );
  });
}
