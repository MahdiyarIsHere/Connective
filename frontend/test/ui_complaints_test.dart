import 'dart:async';

import 'package:connective/main.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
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
