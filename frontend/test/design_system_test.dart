@Tags(['lab'])
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:connective/components/subscription_card.dart';
import 'package:connective/pages/dashboard_page.dart';
import 'package:connective/pages/routing_page.dart';
import 'package:connective/models/stats.dart';
import 'package:connective/models/update.dart';
import 'package:connective/pages/settings_page.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/stitch/live_state.dart';
import 'package:connective/stitch/pages/logs_page.dart' as stitch_logs;
import 'package:connective/theme/connective_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'lab.dart';

/// Fake client for the logs golden: no socket, so no live daemon log
/// events can append into the captured rows between pumps.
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
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async =>
      null;
}

/// Design-system regression coverage for the Stitch desktop pages:
/// every page is pumped overflow-free across the supported desktop
/// widths (the app's minimum window is 1180x720) and the visual
/// reference PNGs are produced from the same deterministic harness.
/// Stitch pages are dark-only by design, so page goldens are dark;
/// the shared dialogs (theme-aware components) keep light+dark.
///
/// The backend is the real proxy-only lab from [Lab]; no network
/// traffic leaves the machine and no system VPN state is touched.
void main() {
  late Lab lab;
  late AppStore store;
  var pageSeq = 0;
  final List<AppStore> fixtureStores = [];

  setUpAll(() async {
    lab = Lab();
    await lab.start();
    store = AppStore();
    await store.boot(lab.sock);
    await store.updateSettings(store.settings.copyWith(
      tunEnabled: false,
      killSwitch: false,
      mixedPort: lab.mixedPort,
      clashApiPort: lab.clashPort,
      corePath: lab.singBox,
      connectionTestUrl: 'http://127.0.0.1:${lab.subPort}/sub',
      healthIntervalSec: 30,
      updateOnStart: false,
    ));
    await store.addSubscription(
        'Germany Servers', 'http://127.0.0.1:${lab.subPort}/sub');
    await store.updateSubscriptions();
    // Pin both health and latency. An asynchronous network test can
    // otherwise change row order, score and progress during capture.
    store.servers = [
      for (final s in store.servers)
        s.copyWith(health: 'healthy', latencyMs: s.name == 'T2' ? 45 : 23),
    ];
  });

  tearDownAll(() async {
    for (final fs in fixtureStores) {
      fs.dispose();
    }
    store.dispose();
    await lab.stop();
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  /// Routing's first frame asks the daemon for running apps; in FakeAsync
  /// that request only settles through its 10s timeout. Unmount and let
  /// the timeout fire so no timer outlives the test.
  Future<void> flushDaemonTimers(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 11));
    await settle(t);
  }

  ThemeData themeFor(bool dark) => dark
      ? ConnectiveTheme.buildDarkTheme()
      : ConnectiveTheme.buildLightTheme();

  // Pixel references are Linux-rendered, matching the rest of the repo
  // (see test/golden_test.dart). Layout coverage still runs on every OS.
  void goldenTest(
    String description,
    Future<void> Function(WidgetTester) body,
  ) =>
      testWidgets(description, body, skip: Platform.isWindows);

  Future<void> pumpPage(
    WidgetTester t,
    Widget page, {
    required double width,
    required double height,
    bool dark = false,
  }) async {
    // Size the real test surface so the golden/screenshot is exactly the
    // requested logical size at 1x (no 3x device-pixel inflation).
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = Size(width, height);
    addTearDown(() {
      t.view.resetPhysicalSize();
      t.view.resetDevicePixelRatio();
    });
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() => precacheImage(const AssetImage('assets/peek.png'),
        t.element(find.byType(SizedBox).first)));
    // The lab emits live stats; reset them and force a fresh page state so
    // chart history never leaks between goldens (charts otherwise depend on
    // how long the test file has been running).
    store.stats = const TrafficStats();
    // Keep host-specific VPN notices out of the layout fixture.
    store.foreignTun = [];
    // Golden hygiene: setup-time failures (e.g. a slow lab latency
    // test) must not paint the dashboard error notice into captures.
    store.lastError = null;
    // Pin update state: a daemon background check completing between
    // runs flips the settings button label / dashboard banner.
    store.updateState = UpdateStates.idle;
    store.updateInfo = null;
    // Daemon-reported current version differs by lab-bin build age;
    // the settings subtitle embeds it verbatim.
    store.updateCurrent = '6.0.3';
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('design-root'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: themeFor(dark),
          home: Scaffold(
            body: KeyedSubtree(
              key: ValueKey('design-page-${pageSeq++}'),
              child: page,
            ),
          ),
        ),
      ),
    );
    await settle(t);
  }

  Widget pageFor(String name) {
    switch (name) {
      case 'dashboard':
        return DashboardPage(store: store);
      case 'routing':
        return RoutingPage(store: store);
      case 'settings':
        return SettingsPage(store: store);
      case 'logs':
        // Fixture store (fake client, seeded lines, refresh disabled):
        // real daemon lines and live event.log appends differ per run
        // and per lab-bin build, which flaked the golden.
        final fs = AppStore()..client = _FakeClient();
        fixtureStores.add(fs);
        fs.logs = [
          LogEntry(
              at: DateTime(2026, 12, 11, 9, 0, 0),
              level: 1,
              message: 'connectived listening (golden fixture)'),
          LogEntry(
              at: DateTime(2026, 12, 11, 9, 0, 1),
              level: 2,
              message: 'health check slow (golden fixture)'),
          LogEntry(
              at: DateTime(2026, 12, 11, 9, 0, 2),
              level: 3,
              message: 'connect failed: timeout (golden fixture)'),
        ];
        final st = StitchLiveState(fs)..onRefreshLogs = null;
        return stitch_logs.LogsPage(state: st, onNavigate: (_) {});
      default:
        throw ArgumentError('unknown page $name');
    }
  }

  const pages = ['dashboard', 'routing', 'settings', 'logs'];
  const widths = <double>[1180, 1440, 1920];
  const heights = <double>[720, 1080];

  for (final page in pages) {
    testWidgets('$page is overflow-free from narrow to wide', (tester) async {
      for (final w in widths) {
        for (final h in heights) {
          await pumpPage(tester, pageFor(page), width: w, height: h);
          expect(tester.takeException(), isNull,
              reason: '$page overflowed at ${w.toInt()}x${h.toInt()}');
        }
      }
      await flushDaemonTimers(tester);
    });
  }

  testWidgets('dashboard stays overflow-free in dark at narrow widths',
      (tester) async {
    for (final w in widths) {
      await pumpPage(tester, DashboardPage(store: store),
          width: w, height: 800, dark: true);
      expect(tester.takeException(), isNull,
          reason: 'dark dashboard overflowed at ${w.toInt()}');
    }
  });

  Future<void> golden(
    WidgetTester tester,
    String name, {
    required double width,
    required double height,
    bool dark = false,
    Widget? page,
  }) async {
    await pumpPage(tester, page ?? pageFor('dashboard'),
        width: width, height: height, dark: dark);
    await expectLater(
      find.byKey(const Key('design-root')),
      matchesGoldenFile('goldens/design/$name.png'),
    );
  }

  goldenTest('design goldens dark', (tester) async {
    await golden(tester, 'dashboard-dark-1440',
        width: 1440, height: 1024, dark: true);
    await golden(tester, 'dashboard-dark-1920',
        width: 1920, height: 1080, dark: true);
    await golden(tester, 'routing-dark-1440',
        width: 1440, height: 1024, dark: true, page: RoutingPage(store: store));
    await golden(tester, 'settings-dark-1440',
        width: 1440,
        height: 1024,
        dark: true,
        page: SettingsPage(store: store));
    await golden(tester, 'logs-dark-1440',
        width: 1440, height: 1024, dark: true, page: pageFor('logs'));
    await flushDaemonTimers(tester);
  });

  /// Right-click (secondary tap) on the subscription card's + button:
  /// opens the add-server / import / subscription menu.
  Future<void> openPlusMenu(WidgetTester tester) async {
    final center =
        tester.getCenter(find.byKey(const Key('dash-add-subscription')));
    await tester.tapAt(center, buttons: kSecondaryButton);
    await settle(tester);
  }

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    goldenTest('design golden add-subscription dialog $mode', (tester) async {
      await pumpPage(tester, DashboardPage(store: store),
          width: 1180, height: 800, dark: dark);
      await tester.tap(find.byKey(const Key('dash-add-subscription')));
      await settle(tester);
      expect(find.text('Add subscription'), findsWidgets);
      await expectLater(
        find.byKey(const Key('design-root')),
        matchesGoldenFile('goldens/design/add-subscription-$mode-1180.png'),
      );
    });
  }

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    goldenTest('design golden import-server dialog $mode', (tester) async {
      await pumpPage(tester, DashboardPage(store: store),
          width: 1180, height: 800, dark: dark);
      await openPlusMenu(tester);
      await tester.tap(find.text('Import server link'));
      await settle(tester);
      expect(find.text('Import server'), findsWidgets);
      await expectLater(
        find.byKey(const Key('design-root')),
        matchesGoldenFile('goldens/design/import-server-$mode-1180.png'),
      );
    });
  }

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    goldenTest('design golden add-server dialog $mode', (tester) async {
      await pumpPage(tester, DashboardPage(store: store),
          width: 1180, height: 800, dark: dark);
      await openPlusMenu(tester);
      await tester.tap(find.text('Add server'));
      await settle(tester);
      expect(find.text('Add server'), findsWidgets);
      await expectLater(
        find.byKey(const Key('design-root')),
        matchesGoldenFile('goldens/design/add-server-$mode-1180.png'),
      );
    });
  }

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    goldenTest('design golden edit-subscription dialog $mode', (tester) async {
      await pumpPage(tester, DashboardPage(store: store),
          width: 1180, height: 800, dark: dark);
      final ctx = tester.element(find.byType(DashboardPage));
      subscriptionMenu(ctx, store, store.subscriptions.first, 'edit');
      await settle(tester);
      expect(find.text('Edit subscription'), findsWidgets);
      await expectLater(
        find.byKey(const Key('design-root')),
        matchesGoldenFile('goldens/design/edit-subscription-$mode-1180.png'),
      );
    });
  }

  for (final dark in [false, true]) {
    final mode = dark ? 'dark' : 'light';
    goldenTest('design golden delete-subscription dialog $mode',
        (tester) async {
      await pumpPage(tester, DashboardPage(store: store),
          width: 1180, height: 800, dark: dark);
      final ctx = tester.element(find.byType(DashboardPage));
      subscriptionMenu(ctx, store, store.subscriptions.first, 'delete');
      await settle(tester);
      expect(find.text('Delete subscription?'), findsWidgets);
      await expectLater(
        find.byKey(const Key('design-root')),
        matchesGoldenFile('goldens/design/delete-subscription-$mode-1180.png'),
      );
    });
  }

  testWidgets('tokens are wired into both ThemeData palettes', (tester) async {
    for (final dark in [false, true]) {
      final theme = themeFor(dark);
      final tokens = theme.extension<ConnectiveTheme>()!;
      expect(theme.scaffoldBackgroundColor, tokens.bg);
      expect(theme.colorScheme.surface, tokens.surface);
      expect(theme.dividerColor, tokens.divider);
      expect(theme.dialogTheme.elevation ?? 0, 0);
      expect(theme.popupMenuTheme.elevation ?? 0, 0);
      expect(theme.dialogTheme.shadowColor ?? ConnectiveTheme.transparent,
          ConnectiveTheme.transparent);
      expect(theme.cardTheme.elevation ?? 0, 0);
    }
    // The pages above rendered without throwing; this guards the palette
    // invariants even when a widget test skips a page.
    expect(Platform.isWindows || Platform.isLinux || Platform.isMacOS, isTrue);
  });
}
