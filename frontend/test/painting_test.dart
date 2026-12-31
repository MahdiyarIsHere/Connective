import 'package:connective/stitch/pages/dashboard_page.dart';
import 'package:connective/stitch/state.dart';
import 'package:connective/stitch/widgets/painting.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
      'long press paints ten alternating passes, pauses and returns home',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final state = ConnectiveState();
    addTearDown(state.dispose);
    Future<void> show({bool visible = true, bool reduced = false}) =>
        tester.pumpWidget(MaterialApp(
          home: MediaQuery(
              data: MediaQueryData(
                  disableAnimations: reduced, size: const Size(1280, 800)),
              child: TickerMode(
                  enabled: visible,
                  child: Scaffold(
                      body: DashboardPage(state: state, onNavigate: (_) {})))),
        ));
    final dial = find.byKey(const Key('connect-button'));
    final canvas = find.byType(PaintedPicture);
    final artist = find.byKey(const Key('painting-robot'));
    PaintedPicture painting() => tester.widget<PaintedPicture>(canvas);
    await show();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(minutes: 31));
    expect(artist, findsNothing);
    expect(canvas, findsNothing);
    await tester.longPress(dial);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    final first = painting().index;
    expect(tester.getRect(canvas).overlaps(tester.getRect(dial)), isFalse);
    for (var i = 0; i < 10; i++) {
      final initial = tester.getCenter(artist).dx;
      await tester.pump(const Duration(milliseconds: 750));
      final dx = tester.getCenter(artist).dx - initial;
      expect(dx, i.isEven ? greaterThan(80) : lessThan(-80));
      expect(painting().pass.row, i);
      expect(painting().pass.finished, isFalse);
      if (i == 4) {
        final before = painting().pass.seconds;
        await show(visible: false);
        await tester.pump(const Duration(seconds: 8));
        await show();
        await tester.pump();
        expect(painting().pass.seconds, before);
      }
      await tester.pump(const Duration(milliseconds: 750));
    }
    expect(painting().pass.finished, isTrue);
    expect(state.isConnected, isTrue,
        reason: 'a long press must not toggle the connection');
    await tester.pump(const Duration(seconds: 4));
    for (var i = 0; i < 80; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(artist, findsNothing);
    expect(canvas, findsNothing);
    expect(find.text('whew! 💦'), findsNothing);
    await tester.longPress(dial);
    await tester.pump();
    expect(painting().index, isNot(first));
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(artist);
    for (var i = 0; i < 36; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(canvas, findsNothing);
    await show(reduced: true);
    await tester.longPress(dial);
    await tester.pump();
    expect(artist, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
