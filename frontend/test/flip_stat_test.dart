import 'package:connective/widgets/flip_stat.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
      'only changed digits fold and rapid samples settle to the latest value',
      (tester) async {
    Future<void> show(String value,
            {bool reduced = false, bool active = true}) =>
        tester.pumpWidget(Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
                data: MediaQueryData(disableAnimations: reduced),
                child: TickerMode(
                    enabled: active,
                    child: Center(
                        child: SizedBox(
                            width: 78,
                            child: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: FlipStat(value,
                                    style:
                                        const TextStyle(fontSize: 18)))))))));
    await show('12.3 KB/s');
    await show('12.4 KB/s');
    await tester.pump(const Duration(milliseconds: 90));
    expect(find.text(' KB/s'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.byType(Transform), findsOneWidget);
    expect(find.bySemanticsLabel('12.4 KB/s'), findsOneWidget);
    await show('102.5 MB/s');
    await tester.pump(const Duration(milliseconds: 90));
    await show('101.6 MB/s');
    await tester.pump(const Duration(milliseconds: 360));
    expect(find.text('101.6 MB/s'), findsOneWidget);
    expect(tester.binding.transientCallbackCount, 0);
    await show('99.9 MB/s');
    await show('0 B/s', reduced: true);
    expect(find.text('0 B/s'), findsOneWidget);
    await show('59s', active: false);
    await show('1m 00s', active: false);
    expect(find.text('1m 00s'), findsOneWidget);
    expect(tester.binding.transientCallbackCount, 0);
  });
}
