import 'package:connective/stitch/widgets/tab_lift.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('hidden tabs skip sidebar widths and resume at the current width',
      (tester) async {
    final widths = <double>[];
    final pages = [
      LayoutBuilder(builder: (_, box) {
        widths.add(box.maxWidth);
        return const SizedBox.expand();
      }),
      const SizedBox.expand(),
    ];
    Future<void> show(int index, double width) => tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: Center(
              child: SizedBox(
                width: width,
                child: TabLift(index: index, pages: pages),
              ),
            ),
          ),
        );
    await show(0, 700);
    await show(1, 700);
    await tester.pump(const Duration(milliseconds: 400));
    widths.clear();
    await show(1, 650);
    await show(1, 600);
    expect(widths, isEmpty);
    await show(0, 600);
    expect(widths, [600]);
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets(
      'pages travel together, reverse in place and respect reduced motion',
      (tester) async {
    Future<void> select(int index, {bool reduced = false}) =>
        tester.pumpWidget(MediaQuery(
            data: MediaQueryData(disableAnimations: reduced),
            child: Directionality(
                textDirection: TextDirection.ltr,
                child: TabLift(index: index, pages: const [
                  ColoredBox(key: Key('a'), color: Colors.red),
                  ColoredBox(key: Key('b'), color: Colors.blue)
                ]))));
    final a = find.byKey(const Key('a'));
    final b = find.byKey(const Key('b'));
    await select(0);
    await select(1);
    await tester.pump(const Duration(milliseconds: 90));
    final top = tester.getTopLeft(a).dy;
    expect(top, greaterThan(0));
    expect(tester.getBottomLeft(b).dy, closeTo(top, .01));
    await select(0);
    expect(tester.getTopLeft(a).dy, closeTo(top, .01));
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.getTopLeft(a).dy, 0);
    expect(b, findsNothing);
    await select(1, reduced: true);
    expect(tester.getTopLeft(b).dy, 0);
    expect(a, findsNothing);
  });

  testWidgets('a third tab joins the moving pages without a jump or gap',
      (tester) async {
    Future<void> select(int index) => tester.pumpWidget(
          Directionality(
              textDirection: TextDirection.ltr,
              child: TabLift(index: index, pages: const [
                ColoredBox(key: Key('top'), color: Colors.red),
                ColoredBox(key: Key('middle'), color: Colors.green),
                ColoredBox(key: Key('bottom'), color: Colors.blue),
              ])),
        );
    final top = find.byKey(const Key('top'));
    final middle = find.byKey(const Key('middle'));
    final bottom = find.byKey(const Key('bottom'));
    await select(1);
    await select(2);
    await tester.pump(const Duration(milliseconds: 90));
    final before = tester.getTopLeft(middle).dy;
    await select(0);
    expect(tester.getTopLeft(middle).dy, closeTo(before, .01));
    expect(tester.getBottomLeft(bottom).dy, closeTo(before, .01));
    await tester.pump(const Duration(milliseconds: 120));
    expect(tester.getTopLeft(middle).dy, lessThan(before));
    expect(tester.getTopLeft(top).dy,
        closeTo(tester.getBottomLeft(middle).dy, .01));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.getTopLeft(top).dy, 0);
    expect(middle, findsNothing);
    expect(bottom, findsNothing);
  });
}
