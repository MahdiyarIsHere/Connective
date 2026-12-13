import 'dart:async';
import 'dart:convert';

import 'package:connective/main.dart';
import 'package:connective/models/stats.dart';
import 'package:connective/pages/dashboard_page.dart' as app_pages;
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/stitch/widgets/traffic_chart.dart';
import 'package:connective/stitch/state.dart';
import 'package:connective/stitch/pages/dashboard_page.dart' as stitch;
import 'package:connective/stitch/widgets/common.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Regression coverage for the 6.0.7 UI complaints:
/// 1. no server-suggestion (quick-switch) UI anywhere,
/// 2. sidebar expands only via its toggle button, never on hover,
/// 3. traffic chart stays inside its card at narrow widths,
/// 4. dashboard customization controls all work and persist.
void main() {
  group('sidebar (complaint 2)', () {
    Future<void> pumpDemoDashboard(
        WidgetTester tester, ConnectiveState state) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: stitch.DashboardPage(state: state, onNavigate: (_) {}),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }

    double sidebarWidth(WidgetTester tester) =>
        tester.getSize(find.byType(ConnectiveSidebar)).width;

    /// The 200ms rail animation needs several frames to progress in
    /// tests (a single pump(duration) only establishes the ticker).
    Future<void> pumpFrames(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    testWidgets('hover never expands or collapses the rail',
        (tester) async {
      final state = ConnectiveState();
      await pumpDemoDashboard(tester, state);
      expect(sidebarWidth(tester), 64);
      expect(find.byKey(const Key('sidebar-toggle')), findsOneWidget);
      expect(find.byTooltip('Expand sidebar'), findsOneWidget);

      // Hover deep into the rail and back out: width must not move.
      final gesture =
          await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.byType(ConnectiveSidebar)));
      await tester.pump(const Duration(milliseconds: 500));
      expect(sidebarWidth(tester), 64, reason: 'hover must not expand');
      await gesture.moveTo(const Offset(900, 100));
      await tester.pump(const Duration(milliseconds: 500));
      expect(sidebarWidth(tester), 64);

      // Expand via the button; hovering away must not collapse it.
      await tester.tap(find.byKey(const Key('sidebar-toggle')));
      await pumpFrames(tester);
      expect(sidebarWidth(tester), 224);
      expect(state.sidebarExpanded, isTrue);
      expect(find.byTooltip('Collapse sidebar'), findsOneWidget);
      await gesture.moveTo(const Offset(900, 100));
      await tester.pump(const Duration(milliseconds: 500));
      expect(sidebarWidth(tester), 224, reason: 'hover-out must not collapse');
      await gesture.removePointer();

      // Collapse again via the same button.
      await tester.tap(find.byKey(const Key('sidebar-toggle')));
      await pumpFrames(tester);
      expect(sidebarWidth(tester), 64);
      expect(state.sidebarExpanded, isFalse);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
    });

    testWidgets('toggle reports through the shell persistence callback',
        (tester) async {
      final state = ConnectiveState();
      final saved = <bool>[];
      state.onSidebarExpandedChanged = saved.add;
      await pumpDemoDashboard(tester, state);

      await tester.tap(find.byKey(const Key('sidebar-toggle')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(saved, [true]);
      await tester.tap(find.byKey(const Key('sidebar-toggle')));
      await tester.pump(const Duration(milliseconds: 50));
      expect(saved, [true, false]);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
    });
  });

  group('sidebar persistence through the real shell', () {
    late AppStore store;

    setUp(() async {
      store = AppStore();
      store.client = _FakeClient();
      await store.boot('fake-sock');
    });

    tearDown(() => store.dispose());

    Future<void> pumpApp(WidgetTester tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(ConnectiveApp(store: store));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('toggle saves sidebarExpanded to preferences',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      await pumpApp(tester);
      final toggle = find.byKey(const Key('sidebar-toggle'));
      expect(toggle, findsOneWidget);
      await tester.tap(toggle);
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.runAsync(() async {
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool('sidebarExpanded'), isTrue);
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
    });

    testWidgets('saved sidebarExpanded=true restores expanded on boot',
        (tester) async {
      SharedPreferences.setMockInitialValues({'sidebarExpanded': true});
      await pumpApp(tester);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      final width =
          tester.getSize(find.byType(ConnectiveSidebar)).width;
      expect(width, 224);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
    });
  });

  group('traffic chart (complaint 3)', () {
    late AppStore store;

    setUp(() async {
      store = AppStore();
      store.client = _FakeClient();
      await store.boot('fake-sock');
      store.lastError = null;
    });

    tearDown(() => store.dispose());

    Rect rectOf(Element element) {
      final box = element.renderObject as RenderBox;
      return box.localToGlobal(Offset.zero) & box.size;
    }

    bool inside(Rect outer, Rect inner) =>
        inner.left >= outer.left - 0.5 &&
        inner.top >= outer.top - 0.5 &&
        inner.right <= outer.right + 0.5 &&
        inner.bottom <= outer.bottom + 0.5;

    testWidgets(
        'chart, axis labels and time labels stay inside the card at a narrow span',
        (tester) async {
      // Saved layout squeezing the traffic panel (span 5 of 12 at the
      // 1180px minimum window): the old fixed-left-64 x-label row and
      // unclipped card let labels stick out here.
      SharedPreferences.setMockInitialValues({
        'connective-bento-layout-v1': jsonEncode({
          'order': ['connection', 'traffic', 'servers'],
          'spans': {'connection': 7, 'traffic': 5, 'servers': 12},
          'heights': <String, int>{},
          'hidden': <String>[],
        }),
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1180, 800);
      addTearDown(tester.view.reset);
      store.connectionState = 'connected';
      store.stats = const TrafficStats(connected: true, durationMs: 3661000);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(body: app_pages.DashboardPage(store: store))));
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      // Seed a short history topping out at 189.1 KB/s (the reported
      // screenshot values), one distinct duration per sample.
      const rates = <(int, int)>[
        (193638, 8000),
        (120000, 15000),
        (45000, 20000),
        (88000, 9000),
      ];
      for (var ri = 0; ri < rates.length; ri++) {
        final (down, up) = rates[ri];
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1050)));
        store.stats = TrafficStats(
          connected: true,
          downRate: down,
          upRate: up,
          downTotal: 3100000000,
          upTotal: 620000000,
          durationMs: 3661000 + (ri + 1) * 1000,
        );
        store.notifyListeners();
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 200));

      expect(tester.takeException(), isNull,
          reason: 'no overflow at narrow span');
      final box = tester.getRect(find.byKey(const Key('dash-chart-box')));
      final chart = tester.getRect(find.byType(TrafficChart));
      expect(inside(box, chart), isTrue,
          reason: 'chart inside card: $chart within $box');
      expect(find.text('189.1 KB/s'), findsOneWidget);
      for (final label in ['189.1 KB/s', '0 B/s']) {
        expect(inside(box, tester.getRect(find.text(label))), isTrue,
            reason: 'y label $label inside card');
      }
      final times = find.textContaining('13:19:');
      expect(times, findsWidgets);
      for (final element in times.evaluate()) {
        expect(inside(box, rectOf(element)), isTrue,
            reason: 'x time label inside card');
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
    });

    testWidgets('TrafficChart hover tooltip never throws at tiny widths',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 600);
      addTearDown(tester.view.reset);
      for (final width in [220.0, 90.0]) {
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: width,
                height: 110,
                child: const TrafficChart(
                  connected: true,
                  upValues: [900000, 1200000, 800000],
                  downValues: [300000, 900000, 500000],
                ),
              ),
            ),
          ),
        ));
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull, reason: 'width $width');
        final gesture =
            await tester.createGesture(kind: PointerDeviceKind.mouse);
        await gesture.addPointer(location: Offset.zero);
        await tester.pump();
        final center = tester.getCenter(find.byType(TrafficChart));
        // Left-of-centre hover took the branch whose clamp bounds
        // inverted (and threw) when the chart was narrower than the
        // tooltip.
        await gesture.moveTo(center + Offset(-width * 0.25, 0));
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull,
            reason: 'mid hover at width $width');
        await gesture.moveTo(Offset(center.dx + width / 2 - 4, center.dy));
        await tester.pump(const Duration(milliseconds: 50));
        expect(tester.takeException(), isNull,
            reason: 'right hover at width $width');
        await gesture.removePointer();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 50));
      }
    });
  });
}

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
  @override
  Future<dynamic> call(String method,
          [Map<String, dynamic>? payload]) async =>
      null;
}
