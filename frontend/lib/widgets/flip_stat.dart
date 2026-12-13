import 'dart:math' as math;

import 'package:flutter/material.dart';

/// One clock per readout. A plain Text handles layout and accessibility at rest.
class FlipStat extends StatefulWidget {
  const FlipStat(this.value, {super.key, required this.style});
  final String value;
  final TextStyle style;

  @override
  State<FlipStat> createState() => _FlipStatState();
}

class _FlipStatState extends State<FlipStat>
    with SingleTickerProviderStateMixin {
  late final _flip = AnimationController(
      vsync: this, value: 1, duration: const Duration(milliseconds: 340));
  bool _enabled = false;
  String _from = '';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _enabled = !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    if (!_enabled && !_flip.isCompleted) _flip.value = 1;
  }

  @override
  void didUpdateWidget(FlipStat oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_enabled || oldWidget.value == widget.value) return;
    // A burst of samples replaces the destination, never queues stale values.
    if (_flip.isAnimating && _flip.value < .5) return;
    _from = oldWidget.value;
    _flip.forward(from: 0);
  }

  @override
  void dispose() {
    _flip.dispose();
    super.dispose();
  }

  static final _runs = RegExp(r'\d+|\D+');
  static final _digits = RegExp(r'\d+');

  @override
  Widget build(BuildContext context) {
    final value = widget.value;
    final style = widget.style;
    final text = Text(value,
        style: style,
        maxLines: 1,
        softWrap: false,
        textDirection: TextDirection.ltr);
    if (_flip.isCompleted) return text;
    final previous = _digits.allMatches(_from).map((m) => m[0]!).toList();
    var index = 0;
    final parts = <Widget>[];
    for (final match in _runs.allMatches(value)) {
      final run = match[0]!;
      if (!_digits.hasMatch(run)) {
        parts.add(Text(run, style: style));
        continue;
      }
      final old = index < previous.length ? previous[index] : '';
      index++;
      for (var i = 0; i < run.length; i++) {
        final place = run.length - 1 - i;
        final before = place < old.length ? old[old.length - 1 - place] : ' ';
        final digit = Text(run[i], style: style);
        parts.add(before == run[i]
            ? digit
            : _Flap(
                clock: _flip,
                place: place,
                old: Text(before, style: style),
                digit: digit,
                color: style.color ??
                    DefaultTextStyle.of(context).style.color ??
                    Colors.grey,
              ));
      }
    }
    return RepaintBoundary(
        child: AnimatedBuilder(
      animation: _flip,
      child: Semantics(
          label: value,
          excludeSemantics: true,
          child: Row(
              mainAxisSize: MainAxisSize.min,
              textDirection: TextDirection.ltr,
              children: parts)),
      builder: (_, child) => _flip.isCompleted ? text : child!,
    ));
  }
}

class _Flap extends AnimatedWidget {
  const _Flap(
      {required Animation<double> clock,
      required this.place,
      required this.old,
      required this.digit,
      required this.color})
      : super(listenable: clock);
  final int place;
  final Widget old, digit;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final delay = math.min(place, 3) * .055;
    final t = (((listenable as Animation<double>).value - delay) / .835)
        .clamp(0.0, 1.0);
    final upper = t < .5;
    final angle = (upper ? t : t - 1) * math.pi;
    final fold = math.sin(angle).abs();
    // The upper leaf folds toward the viewer, then the new lower leaf lands.
    Widget half(Widget face, bool top) => ClipRect(
        child: Align(
            alignment: top ? Alignment.topCenter : Alignment.bottomCenter,
            widthFactor: 1,
            heightFactor: .5,
            child: face));
    return Stack(alignment: Alignment.center, children: [
      Column(mainAxisSize: MainAxisSize.min, children: [
        Opacity(opacity: upper ? fold : 1, child: half(digit, true)),
        Opacity(opacity: upper ? 1 : fold, child: half(old, false)),
      ]),
      Positioned.fill(
        child: Transform(
            alignment: Alignment.center,
            transform: Matrix4.identity()
              ..setEntry(3, 2, .006)
              ..rotateX(-angle),
            child: Align(
                alignment: upper ? Alignment.topCenter : Alignment.bottomCenter,
                child: ColoredBox(
                    color: color.withValues(alpha: fold * .12),
                    child: Opacity(
                        opacity: 1 - fold * .45,
                        child: half(upper ? old : digit, upper))))),
      ),
      Positioned(
          left: 0,
          right: 0,
          child: ColoredBox(
              color: color.withValues(alpha: fold * .28),
              child: const SizedBox(height: .7))),
    ]);
  }
}
