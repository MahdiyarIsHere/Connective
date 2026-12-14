import 'package:flutter/material.dart';
import '../../widgets/connection_robot.dart';
import '../../l10n/labels.dart';

typedef VpnRobotVisualState = RobotPose;

class VpnRobot extends StatelessWidget {
  const VpnRobot(
      {super.key,
      required this.state,
      required this.pointer,
      this.hovered = false,
      this.failed = false,
      this.pressed = false});
  final bool hovered;
  final bool failed;
  final bool pressed;
  final VpnRobotVisualState state;
  final ValueNotifier<Offset?> pointer;
  @override
  Widget build(BuildContext context) => Semantics(
      button: true,
      label: 'VPN: ${localized(context, state.name)}',
      child: Stack(alignment: Alignment.center, children: [
        FractionallySizedBox(
            widthFactor: .74,
            heightFactor: .74,
            alignment: const Alignment(0, -.58),
            child: ConnectionRobot(
                pose: state,
                sweat: failed,
                pointer: pointer,
                hovered: hovered,
                pressed: pressed)),
        Align(
            alignment: const Alignment(0, .67),
            child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.power_settings_new_rounded,
                      size: 15, color: Colors.white),
                  const SizedBox(width: 4),
                  Text(
                      localized(
                          context,
                          switch (state) {
                            RobotPose.connected => 'Disconnect',
                            RobotPose.connecting => 'Working…',
                            RobotPose.disconnected => 'Connect'
                          }),
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w600)),
                ]))),
      ]));
}
