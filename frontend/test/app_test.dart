@Tags(['lab'])
library;

import 'package:connective/main.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'lab.dart';

/// Full-stack widget test: REAL Flutter UI + REAL IPC + REAL backend,
/// driving the Stitch shell (collapsible rail, bento dashboard).
/// Headless (no display needed); backend is proxy-only loopback.
///
/// Rules learned the hard way:
/// - setUp/tearDown run in the real async zone: lab + store boot live here.
/// - testWidgets bodies run in FakeAsync: EVERY backend/store call must
///   be wrapped in tester.runAsync, or real socket IO freezes.
/// - No pumpAndSettle: live backend event streams (stats ticks) rebuild
///   forever; use bounded pump() instead.
void main() {
  late Lab lab;
  late AppStore store;

  setUp(() async {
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
      healthIntervalSec: 30,
      // Hermetic connect verification: verifyOutbound/health probes
      // must prove the lab path against the loopback lab server, not
      // depend on external generate_204 endpoints being reachable
      // from the test host (unreachable externals reset the state to
      // disconnected even though the loopback tunnel is up). The
      // lab /sub handler answers 200 with a non-empty body, which
      // the probe accepts.
      connectionTestUrl: 'http://127.0.0.1:${lab.subPort}/sub',
      // No competing background refreshes during the test.
      updateOnStart: false,
    ));
  });

  tearDown(() async {
    store.dispose();
    await lab.stop();
  });

  Future<void> wide(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  /// Drag the dashboard scroll until [f]'s center is in the viewport.
  Future<void> see(WidgetTester tester, Finder f) async {
    final view = find.byKey(const Key('dash-scroll'));
    final h = tester.view.physicalSize.height / tester.view.devicePixelRatio;
    for (var i = 0; i < 10; i++) {
      double? y;
      try {
        y = f.evaluate().isEmpty ? null : tester.getCenter(f).dy;
      } catch (_) {
        y = null;
      }
      if (y == null) {
        await tester.drag(view, const Offset(0, -500));
        await settle(tester);
        continue;
      }
      if (y > 60 && y < h - 60) break;
      await tester.drag(view, Offset(0, y <= 60 ? 250 : -250));
      await settle(tester);
    }
    await settle(tester);
  }

  /// Flush pending fake-zone timers before teardown (debounces etc.).
  /// 150s: tap-triggered DaemonClient calls create timeout timers in
  /// the fake zone — connection.connect's is 120s (see
  /// daemon_client.dart), so the pump must pass 120s, not just the
  /// old 60s sizing; firing them is harmless if the RPC response
  /// hasn't drained before the test ends (guarded handlers absorb).
  Future<void> flushTimers(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 150));
  }

  testWidgets('dashboard shows backend state and connects', (tester) async {
    if (skipIfHostTunPolluted(lab)) return;
    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);

    // Initial: disconnected dashboard (header + hint + dial).
    expect(find.textContaining('Disconnected'), findsWidgets);
    expect(find.byKey(const Key('connect-button')), findsOneWidget);
    expect(find.byKey(const Key('dash-tun-toggle')), findsOneWidget);
    // Empty state sits below the fold: scroll first.
    await see(tester, find.textContaining('No servers'));
    expect(find.textContaining('No servers'), findsOneWidget);

    // Seed a subscription (real backend, real async zone).
    await tester.runAsync(() =>
        store.addSubscription('Lab', 'http://127.0.0.1:${lab.subPort}/sub'));
    await tester.runAsync(() => store.updateSubscriptions());
    await settle(tester);

    // Subscription card + servers appear inline, no navigation.
    await see(tester, find.text('Lab'));
    expect(find.text('Lab'), findsOneWidget);
    expect(find.text('T1'), findsWidgets);
    expect(find.text('T2'), findsWidgets);

    // Regression guard: the connect probe target stays loopback, so
    // this test never depends on external connectivity.
    expect(store.settings.connectionTestUrl,
        'http://127.0.0.1:${lab.subPort}/sub');

    // Manual-only: pin T1 first (there is no AUTO target anymore),
    // then connect through the dial.
    final t1 = store.servers.firstWhere((s) => s.name == 'T1');
    await tester.runAsync(() => store.selectServer(t1.id));
    await settle(tester);
    expect(store.selectedServerId, t1.id);

    // Connect through the dial (top of page: scroll back first).
    await tester.drag(
        find.byKey(const Key('dash-scroll')), const Offset(0, 3000));
    await settle(tester);
    await tester.tap(find.byKey(const Key('connect-button')));
    var connected = false;
    for (var i = 0; i < 25 && !connected; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(seconds: 2)));
      await settle(tester);
      connected = store.connectionState == 'connected';
    }
    expect(connected, isTrue, reason: 'connect-diag state=${store.connectionState} err=${store.lastError}');

    // Disconnect again.
    await tester.tap(find.byKey(const Key('connect-button')));
    var gone = false;
    for (var i = 0; i < 8 && !gone; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(seconds: 2)));
      await settle(tester);
      gone = store.connectionState == 'disconnected';
    }
    expect(gone, isTrue, reason: 'connect-diag gone state=${store.connectionState} err=${store.lastError}');
    // Drain the disconnect RPC response so its fake-zone 60s timeout
    // timer is cancelled rather than pending at test end.
    await tester.runAsync(() => Future.delayed(const Duration(seconds: 2)));
    await settle(tester);
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('logs page shows backend entries', (tester) async {
    await wide(tester);
    await tester.runAsync(() => store.refreshLogs());
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    // Rail is collapsed at rest: tap the Logs icon.
    await tester.tap(find.byIcon(Icons.terminal));
    await settle(tester);
    expect(find.text('All'), findsOneWidget);
    expect(find.textContaining('connectived'), findsWidgets);
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('settings apply to backend', (tester) async {
    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    await tester.tap(find.byIcon(Icons.tune));
    await settle(tester);
    expect(find.text('General & Startup'), findsOneWidget);
    expect(find.text('Launch on system startup'), findsOneWidget);
    // Auto-connect switch drives the real backend setting.
    final before = store.settings.autoConnect;
    await tester.tap(find.bySemanticsLabel('Auto-connect on launch').last);
    for (var i = 0; i < 10 && store.settings.autoConnect == before; i++) {
      await tester
          .runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
      await settle(tester);
    }
    expect(store.settings.autoConnect, isNot(before));
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('routing page persists TUN and mode', (tester) async {
    Future<void> waitFor(bool Function() cond) async {
      for (var i = 0; i < 10 && !cond(); i++) {
        await tester
            .runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
        await settle(tester);
      }
    }

    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    await tester.tap(find.byIcon(Icons.alt_route));
    await settle(tester);
    expect(find.text('Routing mode'), findsOneWidget);
    // Flip to rules mode through the real radio.
    await tester.tap(find.text('Rules'));
    await waitFor(() => store.settings.routingMode == 'rules');
    expect(store.settings.routingMode, 'rules');
    // Toggle TUN through the real switch (lab boots with it off).
    expect(store.settings.tunEnabled, isFalse);
    await tester.tap(find.bySemanticsLabel('Enable TUN').last);
    await waitFor(() => store.settings.tunEnabled);
    expect(store.settings.tunEnabled, isTrue);
    await tester.tap(find.bySemanticsLabel('Enable TUN').last);
    await waitFor(() => !store.settings.tunEnabled);
    expect(store.settings.tunEnabled, isFalse);
    await tester.tap(find.text('Global'));
    await waitFor(() => store.settings.routingMode == 'global');
    expect(store.settings.routingMode, 'global');
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('routing page Iran Direct bundles routing + DNS modes',
      (tester) async {
    Future<void> waitFor(bool Function() cond) async {
      for (var i = 0; i < 10 && !cond(); i++) {
        await tester
            .runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
        await settle(tester);
      }
    }

    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    await tester.tap(find.byIcon(Icons.alt_route));
    await settle(tester);
    expect(find.text('Routing mode'), findsOneWidget);
    // Force System DNS first so the Iran bundle flip is observable.
    await tester.tap(find.text('System'));
    await waitFor(() => store.settings.dnsMode == 'system');
    expect(store.settings.dnsMode, 'system');
    // One tap on Iran Direct: routing mode + proxy-aware DNS (the
    // backend renders that pair as the Iran DNS profile).
    await tester.tap(find.text('Iran Direct'));
    await waitFor(() => store.settings.routingMode == 'iran-direct');
    expect(store.settings.routingMode, 'iran-direct');
    await waitFor(() => store.settings.dnsMode == 'proxy-aware');
    expect(store.settings.dnsMode, 'proxy-aware');
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('window close hides to tray except on Windows, where it exits',
      () {
    // Minimize-to-tray ON: Linux/macOS close hides (tunnel stays up);
    // Windows close always quits (tray catches minimize instead).
    expect(shouldHideToTrayOnClose(isWindows: false, trayMode: true), isTrue);
    expect(shouldHideToTrayOnClose(isWindows: true, trayMode: true), isFalse);
    // Tray mode OFF: close quits everywhere.
    expect(shouldHideToTrayOnClose(isWindows: false, trayMode: false), isFalse);
    expect(shouldHideToTrayOnClose(isWindows: true, trayMode: false), isFalse);
  });

  testWidgets('large subscription stays usable', (tester) async {
    await wide(tester);
    await tester.runAsync(() => store.addSubscription(
        'Big', 'http://127.0.0.1:${lab.subPort}/sub?n=500'));
    await tester.runAsync(() => store.updateSubscriptions());
    expect(store.servers.length, 500);
    final sw = Stopwatch()..start();
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    sw.stop();
    // ignore: avoid_print
    print('LARGE render+settle: ${sw.elapsedMilliseconds}ms');
    // Search narrows over the 500 rows.
    await see(tester, find.byKey(const Key('dash-search')));
    await tester.enterText(find.byKey(const Key('dash-search')), 'Perf-49');
    await settle(tester);
    expect(find.textContaining('Perf-49'), findsWidgets);
    await tester.enterText(find.byKey(const Key('dash-search')), '');
    await settle(tester);
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
