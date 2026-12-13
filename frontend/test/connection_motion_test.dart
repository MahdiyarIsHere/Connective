import 'package:connective/widgets/connection_robot.dart';
import 'package:connective/widgets/dial_feedback.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the dial sweeps only while busy and settles after success',
      (tester) async {
    Future<void> dial(
            {bool busy = false, bool online = false, bool reduced = false}) =>
        tester.pumpWidget(MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: DialFeedback(busy: busy, connected: online),
        ));
    await dial();
    expect(tester.binding.transientCallbackCount, 0);
    await dial(busy: true);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await dial(online: true);
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await tester.pump(const Duration(milliseconds: 500));
    await dial(online: true);
    expect(tester.binding.transientCallbackCount, 0);
    await dial(busy: true);
    await dial(busy: true, reduced: true);
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('dial responds to input and idles when reduced motion is enabled',
      (tester) async {
    final pointer = ValueNotifier<Offset?>(null);
    addTearDown(pointer.dispose);
    Widget dial(RobotPose pose, {bool reduced = false, bool held = false}) =>
        MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: Center(
              child:
                  ConnectionRobot(pose: pose, pointer: pointer, pressed: held)),
        );
    BlobPainter frame() => tester
        .widget<CustomPaint>(find.descendant(
            of: find.byType(ConnectionRobot),
            matching: find.byType(CustomPaint)))
        .painter! as BlobPainter;
    await tester.pumpWidget(dial(RobotPose.disconnected));
    await tester.pump();
    pointer.value =
        tester.getCenter(find.byType(ConnectionRobot)) + const Offset(60, 0);
    await tester.pumpWidget(dial(RobotPose.disconnected, held: true));
    await tester.pump(const Duration(milliseconds: 80));
    expect(frame().look.dx, greaterThan(0));
    expect(frame().pressure, greaterThan(0));
    await tester.pumpWidget(dial(RobotPose.connected));
    await tester.pump(const Duration(milliseconds: 180));
    expect(frame().arrival, lessThan(.42));
    await tester.pumpWidget(dial(RobotPose.connected, reduced: true));
    await tester.pumpWidget(dial(RobotPose.connecting, reduced: true));
    expect(frame().pose, RobotPose.connecting);
    expect(frame().look, Offset.zero);
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(dial(RobotPose.connected));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(frame().time, greaterThan(0));
    expect(frame().arrival, greaterThan(.62),
        reason: 'resuming motion must not replay a successful connection');
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.binding.transientCallbackCount, 0);
  });
}
