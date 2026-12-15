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
import 'package:connective/stitch/widgets/bento.dart';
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

    testWidgets('hover never expands or collapses the rail', (tester) async {
      final state = ConnectiveState();
      await pumpDemoDashboard(tester, state);
      expect(sidebarWidth(tester), 64);
      expect(find.byKey(const Key('sidebar-toggle')), findsOneWidget);
      expect(find.byTooltip('Expand sidebar'), findsOneWidget);

      // Hover deep into the rail and back out: width must not move.
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: Offset.zero);
      await tester.pump();
      await gesture.moveTo(tester.getCenter(find.byType(ConnectiveSidebar)));
      await tester.pump(const Duration(milliseconds: 500));
      expect(sidebarWidth(tester), 64, reason: 'hover must not expand');
      await gesture.moveTo(const Offset(900, 100));
      await tester.pump(const Duration(milliseconds: 500));
      expect(sidebarWidth(tester), 64);

      // Expand via the button; hovering away must not collapse it.
      final toggle = find.byKey(const Key('sidebar-toggle'));
      final edge = tester.getRect(find.byType(ConnectiveSidebar)).right;
      expect(tester.getRect(toggle).right, greaterThan(edge + 8));
      await tester.tapAt(Offset(edge + 7, tester.getCenter(toggle).dy));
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

    testWidgets('toggle saves sidebarExpanded to preferences', (tester) async {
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
      final width = tester.getSize(find.byType(ConnectiveSidebar)).width;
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
      final times = find.textContaining('01:01:');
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

  group('customization (complaint 4)', () {
    BentoController makeController() => BentoController([
          BentoItemState(
              id: 'connection',
              title: 'Connection',
              defaultSpan: 5,
              defaultHeight: 310),
          BentoItemState(
              id: 'traffic',
              title: 'Live Traffic',
              defaultSpan: 7,
              defaultHeight: 384),
          BentoItemState(
              id: 'servers',
              title: 'Servers',
              defaultSpan: 12,
              defaultHeight: 432),
        ]);

    Future<Map<String, dynamic>> savedLayout() async {
      // saveLayout is fire-and-forget; let the mock prefs drain.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final prefs = await SharedPreferences.getInstance();
      return jsonDecode(prefs.getString(BentoController.storageKey)!)
          as Map<String, dynamic>;
    }

    test('resize, move and hide all persist to the saved layout', () async {
      SharedPreferences.setMockInitialValues({});
      final c = makeController();
      addTearDown(c.dispose);
      final traffic = c.byId('traffic');

      c.resizeBox(traffic, 1); // 7 -> 8
      expect(c.spanOf(traffic), 8);
      c.moveBox(traffic, -1); // swap ahead of Connection
      expect(c.items.first.id, 'traffic');
      c.hideBox(c.byId('servers'));
      expect(c.byId('servers').hidden, isTrue);

      final saved = await savedLayout();
      expect(saved['spans']['traffic'], 8);
      expect((saved['order'] as List).first, 'traffic');
      expect(saved['hidden'], contains('servers'));
    });

    test(
        'layout history restores hidden panels, order and sizes across presets',
        () async {
      SharedPreferences.setMockInitialValues({});
      final c = makeController();
      addTearDown(c.dispose);
      final traffic = c.byId('traffic');
      c.resizeHeight(traffic, 40);
      c.setCustomizing(true);
      c.applyPreset(DashboardLayout.serversFirst);
      c.applyPreset(DashboardLayout.minimal);
      expect(traffic.hidden, isTrue);
      c.undo();
      expect(c.visible.first.id, 'servers');
      expect(traffic.hidden, isFalse);
      c.redo();
      expect(traffic.hidden, isTrue);
      c.hideBox(c.byId('connection'));
      c.hideBox(c.byId('servers'));
      expect(c.visible.single.id, 'servers');
      c.cancelEdits();
      final saved = await savedLayout();
      expect(saved['hidden'], isEmpty);
      expect(saved['order'], BentoController.defaultOrder);
      expect(saved['heights']['traffic'], 424);
      expect(c.canUndo, isFalse);
    });

    testWidgets('preset toolbar previews changes and can cancel them',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1180, 720);
      addTearDown(tester.view.reset);
      final state = ConnectiveState();
      addTearDown(state.dispose);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: stitch.DashboardPage(state: state, onNavigate: (_) {}))));
      Future<void> tap(Finder target) async {
        await tester.tap(target);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
      }

      await tap(find.text('Customize'));
      await tap(find.text('Minimal'));
      expect(find.byKey(const Key('dash-traffic-chart')), findsNothing);
      await tap(find.byTooltip('Undo'));
      expect(find.byKey(const Key('dash-traffic-chart')), findsOneWidget);
      await tap(find.byTooltip('Redo'));
      await tap(find.text('Traffic first'));
      await tap(find.byKey(const Key('bento-height-traffic')));
      await tap(find.widgetWithText(CheckedPopupMenuItem<int>, '480 px'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.getSize(find.byKey(const ValueKey('traffic'))).height,
          480 + 36);
      await tap(find.text('Cancel'));
      expect(find.text('Customize'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('resizeBox clamps at the span limits', () {
      final c = makeController();
      addTearDown(c.dispose);
      final traffic = c.byId('traffic');
      c.setSpan(traffic, BentoController.minSpan);
      c.resizeBox(traffic, -1);
      expect(c.spanOf(traffic), BentoController.minSpan);
      c.setSpan(traffic, BentoController.cols);
      c.resizeBox(traffic, 1);
      expect(c.spanOf(traffic), BentoController.cols);
    });

    test('drag reorder and drag resize stay bounded and persist', () async {
      SharedPreferences.setMockInitialValues({});
      final c = makeController();
      addTearDown(c.dispose);
      c.setCustomizing(true);
      c.reorderBox(c.byId('servers'), c.byId('connection'));
      expect(c.visible.map((e) => e.id).first, 'servers');
      c.resizeBox(c.byId('traffic'), -20);
      expect(c.spanOf(c.byId('traffic')), BentoController.minSpan);
      c.resizeHeight(c.byId('traffic'), -1000);
      expect(c.byId('traffic').naturalHeight, 340);
      c.resizeHeight(c.byId('traffic'), 1000);
      expect(c.byId('traffic').naturalHeight, 680);
      final saved = await savedLayout();
      expect((saved['order'] as List).first, 'servers');
      expect(saved['spans']['traffic'], BentoController.minSpan);
      expect(saved['heights']['traffic'], 680);
      final loaded = makeController();
      addTearDown(loaded.dispose);
      await loaded.loadLayout();
      expect(loaded.visible.map((e) => e.id).first, 'servers');
      expect(loaded.byId('traffic').naturalHeight, 680);
    });

    test('leaving customize mode (Done) saves pending changes', () async {
      SharedPreferences.setMockInitialValues({});
      final c = makeController();
      addTearDown(c.dispose);
      c.setSpan(c.byId('traffic'), 9); // setSpan alone does not save
      c.setCustomizing(false);
      final saved = await savedLayout();
      expect(saved['spans']['traffic'], 9);
    });

    test('resetAndClear restores defaults and removes the saved pref',
        () async {
      SharedPreferences.setMockInitialValues({});
      final c = makeController();
      addTearDown(c.dispose);
      c.resizeBox(c.byId('traffic'), 1);
      c.hideBox(c.byId('servers'));
      expect((await savedLayout())['hidden'], contains('servers'));

      await c.resetAndClear();
      expect(c.items.map((e) => e.id), BentoController.defaultOrder);
      expect(c.spanOf(c.byId('traffic')), 7);
      expect(c.byId('servers').hidden, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(BentoController.storageKey), isNull,
          reason: 'no resurrection race from the old save+clear pair');

      // A fresh controller loads the same defaults (nothing saved).
      final fresh = makeController();
      addTearDown(fresh.dispose);
      await fresh.loadLayout();
      expect(fresh.spanOf(fresh.byId('traffic')), 7);
      expect(fresh.byId('servers').hidden, isFalse);
    });

    testWidgets('customize bar buttons work, apply visibly and persist',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 1024);
      addTearDown(tester.view.reset);
      final state = ConnectiveState();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: stitch.DashboardPage(state: state, onNavigate: (_) {}),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 100));

      // Enter customize mode from the header pill.
      await tester.tap(find.text('Customize'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Done'), findsOneWidget);
      for (final key in [
        'bento-narrow-traffic',
        'bento-widen-traffic',
        'bento-move-earlier-traffic',
        'bento-move-later-traffic',
        'bento-hide-traffic',
      ]) {
        expect(find.byKey(Key(key)), findsOneWidget, reason: key);
      }
      expect(find.byTooltip('Make wider'), findsNWidgets(3));
      expect(find.byTooltip('Hide panel'), findsNWidgets(3));
      expect(find.text('7 col'), findsOneWidget);

      double chartWidth() =>
          tester.getSize(find.byKey(const Key('dash-traffic-chart'))).width;
      final before = chartWidth();

      // Wider: badge and chart apply immediately.
      await tester.tap(find.byKey(const Key('bento-widen-traffic')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(find.text('8 col'), findsOneWidget);
      expect(chartWidth(), greaterThan(before));

      // Narrower twice lands back below the start.
      await tester.tap(find.byKey(const Key('bento-narrow-traffic')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      await tester.tap(find.byKey(const Key('bento-narrow-traffic')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(find.text('6 col'), findsOneWidget);
      expect(chartWidth(), lessThan(before));

      // Move earlier swaps the visual order; the button then disables
      // at the front instead of silently doing nothing.
      final connectionX = tester.getCenter(find.text('CONNECTION')).dx;
      expect(tester.getCenter(find.text('LIVE TRAFFIC')).dx,
          greaterThan(connectionX));
      await tester.tap(find.byKey(const Key('bento-move-earlier-traffic')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(tester.getCenter(find.text('LIVE TRAFFIC')).dx,
          lessThan(tester.getCenter(find.text('CONNECTION')).dx));
      final earlier = tester.widget<IconButton>(
          find.byKey(const Key('bento-move-earlier-traffic')));
      expect(earlier.onPressed, isNull,
          reason: 'at the front, Move earlier is disabled');

      // Hide removes the panel; the header chip restores it.
      await tester.tap(find.byKey(const Key('bento-hide-traffic')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(find.byKey(const Key('dash-traffic-chart')), findsNothing);
      expect(find.text('Live Traffic'), findsOneWidget,
          reason: 'restore chip in the header');
      await tester.tap(find.byTooltip('Show panel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(find.byKey(const Key('dash-traffic-chart')), findsOneWidget);

      // Done leaves customize mode and saves (checked below).
      await tester.tap(find.text('Done'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(find.byKey(const Key('bento-widen-traffic')), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.runAsync(() async {
        final prefs = await SharedPreferences.getInstance();
        final saved = jsonDecode(prefs.getString(BentoController.storageKey)!)
            as Map<String, dynamic>;
        expect(saved['spans']['traffic'], 6);
        expect((saved['order'] as List).first, 'traffic');
        expect(saved['hidden'], isEmpty);
      });

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 100));
    });

    testWidgets('card drag reorders and corner drag resizes the live grid',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1440, 1024);
      addTearDown(tester.view.reset);
      final state = ConnectiveState();
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: stitch.DashboardPage(state: state, onNavigate: (_) {}),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(find.text('Customize'));
      await tester.pump(const Duration(milliseconds: 120));

      final source = tester.getCenter(find.text('LIVE TRAFFIC'));
      final target = tester.getCenter(find.text('CONNECTION'));
      final drag = await tester.startGesture(source);
      await tester.pump(const Duration(milliseconds: 180));
      await drag.moveTo(target);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const Key('bento-drop')), findsOneWidget);
      await drag.up();
      await tester.pump(const Duration(milliseconds: 280));
      expect(tester.getCenter(find.text('LIVE TRAFFIC')).dx,
          lessThan(tester.getCenter(find.text('CONNECTION')).dx));

      final before =
          tester.getSize(find.byKey(const Key('dash-traffic-chart')));
      final handle = find.byKey(const Key('bento-resize-traffic'));
      final resize = await tester.startGesture(tester.getCenter(handle));
      await resize.moveBy(const Offset(120, 48));
      await tester.pump(const Duration(milliseconds: 100));
      await resize.up();
      await tester.pump(const Duration(milliseconds: 280));
      final expanded =
          tester.getSize(find.byKey(const Key('dash-traffic-chart')));
      expect(expanded.width, greaterThan(before.width));
      expect(expanded.height, greaterThan(before.height));

      final shrink = await tester.startGesture(tester.getCenter(handle));
      await shrink.moveBy(const Offset(-300, -80));
      await tester.pump(const Duration(milliseconds: 100));
      await shrink.up();
      await tester.pump(const Duration(milliseconds: 280));
      final after = tester.getSize(find.byKey(const Key('dash-traffic-chart')));
      expect(after.width, lessThan(expanded.width));
      expect(after.height, lessThan(expanded.height));
      final chart = tester.getRect(find.byKey(const Key('dash-traffic-chart')));
      final chartBox = tester.getRect(find.byKey(const Key('dash-chart-box')));
      expect(chartBox.inflate(.5).contains(chart.topLeft), isTrue);
      expect(chartBox.inflate(.5).contains(chart.bottomRight), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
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
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async =>
      null;
}
