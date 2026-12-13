import 'dart:math' as math;

import 'package:flutter/material.dart';

/// An indeterminate sweep during the request, then one ripple when the blob
/// lands. A rebuild or a return to the dashboard never replays the ripple.
class DialFeedback extends StatefulWidget {
  final bool busy;
  final bool connected;
  const DialFeedback({super.key, required this.busy, required this.connected});

  @override
  State<DialFeedback> createState() => _DialFeedbackState();
}

class _DialFeedbackState extends State<DialFeedback>
    with SingleTickerProviderStateMixin {
  late final _clock = AnimationController(
      vsync: this, value: 1, duration: const Duration(milliseconds: 850));
  bool _enabled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    if (enabled == _enabled) return;
    _enabled = enabled;
    if (enabled && widget.busy) {
      _clock.repeat();
    } else {
      _clock.value = 1;
    }
  }

  @override
  void didUpdateWidget(DialFeedback oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_enabled) return;
    if (widget.busy && !oldWidget.busy) {
      _clock.repeat();
    } else if (!widget.busy &&
        (oldWidget.busy || oldWidget.connected != widget.connected)) {
      if (widget.connected) {
        _clock.forward(from: 0);
      } else {
        _clock.value = 1;
      }
    }
  }

  @override
  void dispose() {
    _clock.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: RepaintBoundary(
          child: CustomPaint(
              painter: _DialPainter(_clock, _enabled && widget.busy)),
        ),
      );
}

class _DialPainter extends CustomPainter {
  final Animation<double> clock;
  final bool busy;
  _DialPainter(this.clock, this.busy) : super(repaint: clock);

  @override
  void paint(Canvas canvas, Size size) {
    final t = clock.value;
    if (t == 1 && !busy) return;
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 - 5.5;
    if (radius <= 0) return;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.4;
    if (busy) {
      final phase = t * math.pi * 2;
      final sweep = 1.65 - .9 * math.cos(phase);
      final rect = Rect.fromCircle(center: center, radius: radius);
      canvas.drawArc(rect, phase - sweep, sweep, false,
          paint..color = const Color(0xffc5aaff));
      canvas.drawArc(rect, phase + math.pi - sweep * .5, sweep * .5, false,
          paint..color = const Color(0xff91beff));
    } else {
      final progress = Curves.easeOutCubic.transform(t);
      paint.color = const Color(0xff68dfbb).withValues(alpha: 1 - t);
      canvas.drawCircle(center, radius * (.68 + .32 * progress), paint);
      if (t > .48) {
        final landing = (t - .48) / .52;
        canvas.drawCircle(
            center, radius * (.83 + .17 * landing), paint..strokeWidth = 1.4);
      }
    }
  }

  @override
  bool shouldRepaint(_DialPainter old) =>
      old.busy != busy || old.clock != clock;
}
