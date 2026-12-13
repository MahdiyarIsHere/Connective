import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderOffstage;

import '../theme.dart';

/// Move only the page area. Visited pages retain their filters and scroll state.
class TabLift extends StatefulWidget {
  const TabLift({super.key, required this.index, required this.pages});
  final int index;
  final List<Widget> pages;
  @override
  State<TabLift> createState() => _TabLiftState();
}

class _TabLiftState extends State<TabLift> with SingleTickerProviderStateMixin {
  late final _travel =
      AnimationController(vsync: this, value: 1, duration: C.liftDuration)
        ..addStatusListener(_finish);
  late final _visited = <int>{widget.index};
  // Positions are in viewport heights. All visible pages share one translation.
  late Map<int, double> _starts = {widget.index: 0};
  bool _reduced = false;

  double _shift(int destination) =>
      -_starts[destination]! * C.liftCurve.transform(_travel.value);

  void _finish(AnimationStatus status) {
    if (status == AnimationStatus.completed && _starts.length > 1) {
      setState(_settle);
    }
  }

  void _settle() {
    _starts = {widget.index: 0};
    _travel.stop();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = MediaQuery.disableAnimationsOf(context);
    if (_reduced) _settle();
  }

  @override
  void didUpdateWidget(TabLift oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index == widget.index) return;
    _visited.add(widget.index);
    if (_reduced) return _settle();

    // Keep both visible pages in place on a reversal or a third tap. A new
    // destination joins at the leading edge, with no empty space in between.
    final shift = _shift(oldWidget.index);
    _starts = {
      for (final page in _starts.entries)
        if ((page.value + shift).abs() < 1) page.key: page.value + shift,
    };
    _starts.putIfAbsent(widget.index, () {
      final down = widget.index > oldWidget.index;
      final edge = _starts.values.reduce(down ? math.min : math.max);
      return edge + (down ? -1 : 1);
    });
    if (_starts[widget.index]!.abs() < .001) return _settle();
    _travel.forward(from: 0);
  }

  @override
  void dispose() {
    _travel.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ClipRect(
        child: Stack(fit: StackFit.expand, children: [
          for (final i in _visited) _page(i),
        ]),
      );

  Widget _page(int i) {
    final active = i == widget.index;
    final start = _starts[i];
    return _TabOffstage(
      key: ValueKey(i),
      offstage: start == null,
      child: TickerMode(
        enabled: active,
        child: ExcludeFocus(
          excluding: !active,
          child: ExcludeSemantics(
            excluding: !active,
            child: IgnorePointer(
              ignoring: !active,
              child: AnimatedBuilder(
                animation: start == null ? kAlwaysDismissedAnimation : _travel,
                child: RepaintBoundary(child: widget.pages[i]),
                builder: (_, child) => FractionalTranslation(
                  translation: Offset(
                      0, start == null ? 0 : start + _shift(widget.index)),
                  child: child,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// Regular Offstage propagates every intermediate sidebar width to every
// visited tab. Keep hidden pages mounted at their last visible size. Their
// layout still runs for content changes, and catches up before they paint.
class _TabOffstage extends Offstage {
  const _TabOffstage(
      {required super.key, required super.offstage, super.child});

  @override
  RenderOffstage createRenderObject(BuildContext context) =>
      _RenderTabOffstage(offstage: offstage);
}

class _RenderTabOffstage extends RenderOffstage {
  _RenderTabOffstage({required super.offstage});

  BoxConstraints? _visibleConstraints;

  @override
  void performLayout() {
    if (offstage) {
      child?.layout(_visibleConstraints ?? constraints);
      return;
    }
    _visibleConstraints = constraints;
    super.performLayout();
  }
}
