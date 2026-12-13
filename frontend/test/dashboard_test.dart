@Tags(['lab'])
library;

import 'package:connective/main.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'lab.dart';

/// Stitch dashboard coverage: the generated bento cockpit (dial connect,
/// servers panel) against the REAL
/// backend via the live adapter. Same harness rules as app_test.dart:
/// boot in setUp, every backend/store call in tester.runAsync, bounded
/// pump(). The page scrolls (SingleChildScrollView, key `dash-scroll`);
/// rows below the fold are scrolled into view like a real user would.
void main() {
  late Lab lab;
  late AppStore store;

  setUp(() async {
    lab = Lab();
    await lab.start();
    store = AppStore();
    await store.boot(lab.sock);
    // Point the daemon's outbound-verification probe at the lab's own
    // HTTP server. The default probe (plus the daemon's hard-coded
    // gstatic/cloudflare/example fallbacks, raced concurrently with
    // first-success-wins) needs external DNS + egress through the
    // loopback shadowsocks servers; where that is unavailable or
    // slow, verifyOutbound fails, the daemon resets the machine,
    // and the connect test sees a bare `disconnected` with no error
    // even though the core and selected server are fine. The lab
    // /sub endpoint answers 200 with a body, which the probe accepts,
    // and the local primary wins the race before any external
    // fallback can fail the connect.
    await store.updateSettings(store.settings.copyWith(
      tunEnabled: false,
      killSwitch: false,
      mixedPort: lab.mixedPort,
      clashApiPort: lab.clashPort,
      corePath: lab.singBox,
      healthIntervalSec: 30,
      updateOnStart: false,
      connectionTestUrl: 'http://127.0.0.1:${lab.subPort}/sub',
    ));
  });

  tearDown(() async {
    store.dispose();
    await lab.stop();
  });

  /// The stitch cockpit is a wide desktop layout; drive tests at a
  /// desktop-sized surface (the app's minimum window is 1180x720).
  Future<void> wide(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  bool wasFound(WidgetTester tester, Finder f) {
    try {
      return f.evaluate().isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  double? centerYOf(WidgetTester tester, Finder f) {
    try {
      return tester.getCenter(f).dy;
    } catch (_) {
      return null;
    }
  }

  /// Drag the page scroll until [f]'s center sits inside the viewport.
  Future<void> see(WidgetTester tester, Finder f) async {
    final view = find.byKey(const Key('dash-scroll'));
    final h = tester.view.physicalSize.height / tester.view.devicePixelRatio;
    for (var i = 0; i < 10; i++) {
      final y = wasFound(tester, f) ? centerYOf(tester, f) : null;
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

  Future<void> flushTimers(WidgetTester tester) async {
    // 150s: tap-triggered DaemonClient calls create their timeout
    // timers in the fake zone — connection.connect's is 120s (see
    // daemon_client.dart), so the old 90s pump (sized for the 60s
    // timers) left it pending at test end. If the RPC response
    // hasn't drained (real-zone socket) by then it reads as a
    // pending timer; pumping past 120s fires it harmlessly (the
    // store's guarded handlers absorb the timeout).
    await tester.pump(const Duration(seconds: 150));
  }

  Future<void> seedLab(WidgetTester tester) async {
    await tester.runAsync(() =>
        store.addSubscription('Lab', 'http://127.0.0.1:${lab.subPort}/sub'));
    await tester.runAsync(() => store.updateSubscriptions());
  }

  testWidgets('dashboard loads connection, subs and servers on one page',
      (tester) async {
    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);

    // Connection panel: dial + disconnected state, add-subscription
    // entry point on the subscription card.
    expect(find.textContaining('Disconnected'), findsWidgets);
    expect(find.byKey(const Key('connect-button')), findsOneWidget);
    expect(find.byKey(const Key('dash-add-subscription')), findsOneWidget);
    // Empty state guides the user (below the fold: scroll first).
    await see(tester, find.textContaining('No servers'));
    expect(find.textContaining('No servers'), findsOneWidget);

    await seedLab(tester);
    await settle(tester);

    // Subscription card + server rows appear inline, no navigation.
    await see(tester, find.text('T1'));
    expect(find.text('Lab'), findsOneWidget);
    expect(find.textContaining('2 servers'), findsWidgets);
    expect(find.text('T1'), findsWidgets);
    expect(find.text('T2'), findsWidgets);
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('add subscription flow from the dashboard', (tester) async {
    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);

    // The + entry point opens the existing add dialog in place.
    await see(tester, find.byKey(const Key('dash-add-subscription')));
    await tester.tap(find.byKey(const Key('dash-add-subscription')));
    await settle(tester);
    expect(find.text('Add subscription'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Lab');
    await tester.enterText(
        find.widgetWithText(TextField, 'Subscription URL (https://…)'),
        'http://127.0.0.1:${lab.subPort}/sub');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.runAsync(() => Future.delayed(const Duration(seconds: 1)));
    await settle(tester);

    // Still on the dashboard: sub appears with T1/T2.
    await tester.runAsync(() => store.updateSubscriptions());
    await settle(tester);
    await see(tester, find.text('T1'));
    expect(find.text('Lab'), findsOneWidget);
    expect(find.text('T1'), findsWidgets);
    expect(find.text('T2'), findsWidgets);
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('server row selection reflects in connection panel',
      (tester) async {
    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    await seedLab(tester);
    await settle(tester);
    final t2 = store.servers.firstWhere((s) => s.name == 'T2');

    // Tapping a server row selects it (and switches the tunnel in
    // stitch semantics); the applied selection lands in the store.
    await see(tester, find.text('T2'));
    await tester.tap(find.text('T2').first);
    for (var i = 0; i < 12 && store.selectedServerId != t2.id; i++) {
      await tester
          .runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
      await settle(tester);
    }
    expect(store.selectedServerId, t2.id);
    // Manual mode helper + headline name the pinned server.
    expect(find.textContaining('Manual — T2 pinned'), findsWidgets);
    expect(find.textContaining('T2'), findsWidgets);

    // There is no AUTO tab/mode anymore: the selection above stays
    // pinned (no tap can switch selection back to automatic).
    expect(find.text('Auto'), findsNothing);
    expect(store.selectedServerId, t2.id);
    // The row tap started a real lab connect; let it settle (and tear
    // down) so no store retry timers leak past the test.
    const busy = {
      'testing',
      'selecting',
      'connecting',
      'starting-core',
      'initializing-tun',
      'applying-routing',
      'reconnecting',
      'disconnecting',
    };
    for (var i = 0; i < 24 && busy.contains(store.connectionState); i++) {
      await tester
          .runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
      await settle(tester);
    }
    if (store.connectionState == 'connected') {
      await tester.tap(find.byKey(const Key('connect-button')));
      for (var i = 0; i < 16 && busy.contains(store.connectionState); i++) {
        await tester
            .runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
        await settle(tester);
      }
      // Drain the disconnect RPC response in the real zone so its
      // 60s fake-zone timeout timer is cancelled, not left pending
      // (CI-only failure: locally the connect fails fast instead).
      await tester
          .runAsync(() => Future.delayed(const Duration(seconds: 2)));
      await settle(tester);
    }
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('connect button toggles tunnel to the selected server',
      (tester) async {
    if (skipIfHostTunPolluted(lab)) return;
    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    await seedLab(tester);
    await settle(tester);

    final t2 = store.servers.firstWhere((s) => s.name == 'T2');
    await tester.runAsync(() => store.selectServer(t2.id));
    await settle(tester);

    // Regression guard: verification must probe the lab endpoint,
    // not an external URL (see setUp). Losing this is what left the
    // state stuck at `disconnected` after a failed verify.
    expect(
        store.settings.connectionTestUrl, 'http://127.0.0.1:${lab.subPort}/sub',
        reason: 'connect-diag probe=${store.settings.connectionTestUrl}');

    // Connect from the dial (scroll it into view first: a tap on an
    // off-screen dial silently misses and the state never leaves
    // `disconnected`).
    await tester.ensureVisible(find.byKey(const Key('connect-button')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('connect-button')));
    var connected = false;
    // 30s, matching the app/store connect tests: core start +
    // outbound verification legitimately outlasts 15s on slow or
    // loaded runners (verify alone budgets 2x10s probe rounds).
    for (var i = 0; i < 30 && !connected; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(seconds: 1)));
      await settle(tester);
      connected = store.connectionState == 'connected';
    }
    if (!connected) {
      // Carry the daemon's own reason in the failure (the reporter
      // greps connect-diag lines; raw logs are not readable in CI).
      try {
        await tester.runAsync(() => store.refreshLogs());
      } catch (_) {}
      final lines = [
        for (final e in store.logs)
          if (e.message.contains('verification failed') ||
              e.message.contains('no working path') ||
              e.message.contains('connect failed'))
            e.message,
      ];
      final first = lines.isEmpty ? '' : lines.first;
      expect(connected, isTrue,
          reason: 'connect-diag state=${store.connectionState} '
              'err=${store.lastError} '
              'probe=${store.settings.connectionTestUrl} '
              '${first.length > 350 ? first.substring(0, 350) : first}');
    }
    // The real backend connected to the SELECTED server, not AUTO.
    expect(store.activeServerId, t2.id,
        reason:
            'connect-diag active=${store.activeServerId} want=${t2.id} state=${store.connectionState}');
    expect(find.textContaining('Connected'), findsWidgets);

    // Disconnect from the same dial.
    await tester.ensureVisible(find.byKey(const Key('connect-button')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('connect-button')));
    var gone = false;
    for (var i = 0; i < 20 && !gone; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(seconds: 1)));
      await settle(tester);
      gone = store.connectionState == 'disconnected';
    }
    expect(gone, isTrue,
        reason:
            'connect-diag gone state=${store.connectionState} err=${store.lastError}');
    // Drain the disconnect RPC response (see selection test).
    await tester.runAsync(() => Future.delayed(const Duration(seconds: 2)));
    await settle(tester);
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('search filters rows, ping and TUN toggle drive backend',
      (tester) async {
    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    await seedLab(tester);
    await settle(tester);

    // Before filtering T2 shows once, in its server row (there is no
    // quick-switch/suggestion card duplicating it).
    await see(tester, find.text('T2'));
    expect(find.text('T2'), findsOneWidget);
    expect(find.text('Quick Switch · Fastest'), findsNothing);
    expect(find.text('One-click connect'), findsNothing);

    // Search narrows the server rows; nothing else resurfaces T2.
    await see(tester, find.byKey(const Key('dash-search')));
    await tester.enterText(find.byKey(const Key('dash-search')), 'T1');
    await settle(tester);
    expect(find.text('T1'), findsWidgets);
    expect(find.text('T2'), findsNothing);
    await tester.enterText(find.byKey(const Key('dash-search')), '');
    await settle(tester);
    await see(tester, find.text('T2'));
    expect(find.text('T2'), findsOneWidget);

    final tests = find.byKey(const Key('dash-test-all'));
    await see(tester, tests);
    await tester.tap(tests);
    await settle(tester);
    expect(find.text('Download speed test'), findsOneWidget);
    await tester.tap(find.text('Real delay test'));
    var pinged = false;
    for (var i = 0; i < 20 && !pinged; i++) {
      await tester
          .runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
      await settle(tester);
      pinged = store.servers.any((s) => s.latencyMs >= 0);
    }
    expect(pinged, isTrue);

    // The header TUN pill drives the real backend setting.
    final tun = store.settings.tunEnabled;
    expect(find.byKey(const Key('dash-tun-toggle')), findsOneWidget);
    await tester.tap(find.byKey(const Key('dash-tun-toggle')));
    for (var i = 0; i < 10 && store.settings.tunEnabled == tun; i++) {
      await tester
          .runAsync(() => Future.delayed(const Duration(milliseconds: 500)));
      await settle(tester);
    }
    expect(store.settings.tunEnabled, isNot(tun));
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 3)));

  testWidgets('servers panel merges subscriptions into expandable sections',
      (tester) async {
    await wide(tester);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await settle(tester);
    await seedLab(tester);
    await settle(tester);

    // One section per subscription, servers expanded by default.
    await see(tester, find.text('Lab'));
    final header = find.byWidgetPredicate(
        (w) => w.key?.toString().contains('dash-sub-header-') ?? false);
    expect(header, findsOneWidget);
    expect(find.byTooltip('Update subscription'), findsOneWidget);
    expect(find.descendant(of: header, matching: find.byTooltip('Server tests')), findsOneWidget);
    expect(find.byTooltip('Delete subscription'), findsOneWidget);
    await see(tester, find.text('T1'));
    final expandedCount = find.text('T1').evaluate().length;
    expect(expandedCount, greaterThanOrEqualTo(1),
        reason: 'the server row shows T1 (no quick-switch duplicate)');

    // Tapping the header collapses the section: the server row goes.
    await tester.tap(header);
    await settle(tester);
    expect(find.text('T1').evaluate().length, expandedCount - 1);

    // Tapping again re-expands.
    await tester.tap(header);
    await settle(tester);
    expect(find.text('T1').evaluate().length, expandedCount);

    // Delete asks first; cancelling keeps the subscription.
    await tester.tap(find.byTooltip('Delete subscription'));
    await settle(tester);
    expect(find.text('Delete subscription?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(store.subscriptions, isNotEmpty);
    await flushTimers(tester);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
