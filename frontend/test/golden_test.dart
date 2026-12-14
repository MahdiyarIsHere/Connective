@Tags(['lab'])
library;

import 'dart:io' show Platform;

import 'package:connective/main.dart';
import 'package:connective/models/stats.dart';
import 'package:connective/models/update.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'lab.dart';

/// Headless visual goldens: real widgets + real backend state, rendered
/// with test fonts. Review with: open build/.../goldens/*.png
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

  tearDown(() async {
    store.dispose();
    await lab.stop();
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> pumpApp(WidgetTester t) async {
    // Finish real asset I/O before pinning state from the live daemon.
    await t.pumpWidget(const SizedBox.shrink());
    await t.runAsync(() => precacheImage(const AssetImage('assets/peek.png'),
        t.element(find.byType(SizedBox).first)));
    // Pin update state (see design_system_test): no banner/label flips.
    store.updateState = UpdateStates.idle;
    store.updateInfo = null;
    store.updateCurrent = '6.0.3';
    // Resize the real test surface: a SizedBox larger than the
    // 800x600 default surface just gets clamped by the root RenderView.
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1440, 1024);
    addTearDown(t.view.reset);
    await t.pumpWidget(ConnectiveApp(store: store));
  }

  testWidgets('golden dashboard disconnected', (t) async {
    // Hermetic layout golden: the foreign-TUN banner reflects live host
    // state (another VPN up on the build machine must not change a
    // layout golden). Banner logic itself is covered by the dashboard
    // conditional + backend OtherTunInterfaces unit tests.
    store.foreignTun = [];
    store.lastError = null;
    store.stats = const TrafficStats();
    await pumpApp(t);
    await settle(t);
    await expectLater(find.byType(ConnectiveApp),
        matchesGoldenFile('goldens/dashboard-disconnected.png'));
  },
      skip: Platform
          .isWindows); // Linux-rendered pixel references; see docs/WINDOWS.md

  testWidgets('golden servers panel', (t) async {
    store.foreignTun = [];
    store.lastError = null;
    store.stats = const TrafficStats();
    await pumpApp(t);
    await settle(t);
    // Scroll the first server row into the upper half for a stable
    // capture (stitch rows don't expand; the panel is the subject).
    final srv = store.servers.first;
    final view = find.byKey(const Key('dash-scroll'));
    for (var i = 0; i < 10; i++) {
      double y = 1000;
      try {
        y = t.getCenter(find.text(srv.displayName)).dy;
      } catch (_) {}
      if (y > 180 && y < 420) break;
      await t.drag(view, Offset(0, y <= 180 ? 200 : -200));
      await settle(t);
    }
    await expectLater(find.byType(ConnectiveApp),
        matchesGoldenFile('goldens/servers-panel.png'));
  },
      skip: Platform
          .isWindows); // Linux-rendered pixel references; see docs/WINDOWS.md

  testWidgets('golden dashboard connected', (t) async {
    // Visual-state golden only: seed the connected presentation
    // directly (real connect/disconnect behavior is covered by
    // dashboard_test/app_test). Zeroed stats keep the chart on its
    // deterministic synthetic waveform.
    store.foreignTun = [];
    store.lastError = null;
    store.connectionState = 'connected';
    store.activeServerId = store.servers.first.id;
    store.stats = const TrafficStats(connected: true);
    await pumpApp(t);
    await settle(t);
    await expectLater(find.byType(ConnectiveApp),
        matchesGoldenFile('goldens/dashboard-connected.png'));
  },
      skip: Platform
          .isWindows); // Linux-rendered pixel references; see docs/WINDOWS.md
}
