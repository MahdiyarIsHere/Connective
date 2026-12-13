import 'package:connective/stitch/pages/dashboard_page.dart';
import 'package:connective/stitch/state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Notices extends ConnectiveState {
  @override
  bool get isLive => true;
  @override
  bool backendAlive = false;
  @override
  String foreignTunText = 'tun0';
  @override
  bool routingPendingReconnect = true;
}

void main() {
  testWidgets(
      'dismissal lasts for one incident and leaves other actions intact',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final state = _Notices();
    addTearDown(state.dispose);
    var retries = 0;
    state.onReconnect = () => retries++;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: DashboardPage(state: state, onNavigate: (_) {}))));
    await tester.pump(const Duration(milliseconds: 400));
    final close = find.byTooltip('Close');
    expect(close, findsNWidgets(3));
    await tester.tap(close.first);
    await tester.pump();
    state.poke();
    await tester.pump();
    expect(find.text('Retry'), findsNothing);
    expect(retries, 0);
    expect(find.text('Reconnect'), findsOneWidget);
    await tester.tap(close.first);
    await tester.pump();
    expect(find.textContaining('tun0'), findsNothing);
    state
      ..backendAlive = true
      ..foreignTunText = 'tun1'
      ..poke();
    await tester.pump();
    expect(find.textContaining('tun1'), findsOneWidget);
    state
      ..backendAlive = false
      ..poke();
    await tester.pump();
    await tester.tap(find.text('Retry'));
    expect(retries, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
