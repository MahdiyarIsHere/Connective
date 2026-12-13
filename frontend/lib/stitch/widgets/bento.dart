import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme.dart';
import 'common.dart';

/// Bento customize: panel order/spans/heights/hidden persisted with
/// shared_preferences under 'connective-bento-layout-v1' as JSON
/// {order, spans, heights, hidden}. Layouts saved before the
/// 'subscription' (quick-switch) panel was removed migrate on load:
/// the unknown id is dropped and short rows are stretched to fill.

class BentoItemState {
  final String id;
  final String title;
  final int defaultSpan;
  final double defaultHeight;
  int span;
  double? height; // minHeight px (220..680 when set)
  bool hidden;
  BentoItemState(
      {required this.id,
      required this.title,
      required this.defaultSpan,
      required this.defaultHeight,
      int? span,
      this.height,
      this.hidden = false})
      : span = span ?? defaultSpan;

  double get naturalHeight => height ?? defaultHeight;
}

class BentoController extends ChangeNotifier {
  static const storageKey = 'connective-bento-layout-v1';
  static const defaultOrder = ['connection', 'traffic', 'servers'];
  static const cols = 12;
  static const minSpan = 3;

  final List<BentoItemState> items;
  bool customizing = false;
  String? resizingId;
  String? squeezedId;

  /// robotReact('start'|'drop'|'cancel'|'away'|'resize')
  ValueChanged<String>? onRobotReact;

  BentoController(this.items);

  BentoItemState byId(String id) => items.firstWhere((e) => e.id == id);
  List<BentoItemState> get visible => items.where((e) => !e.hidden).toList();
  List<BentoItemState> get hiddenItems => items.where((e) => e.hidden).toList();

  int spanOf(BentoItemState b) => b.span.clamp(minSpan, cols);

  /// Public notify for grid/handle code.
  void poke() => notifyListeners();

  void setCustomizing(bool v) {
    customizing = v;
    notifyListeners();
  }

  void setSpan(BentoItemState b, int span) {
    b.span = span.clamp(minSpan, cols);
    notifyListeners();
  }

  void setHeight(BentoItemState b, double px) {
    b.height = px.clamp(220, 680).roundToDouble();
    notifyListeners();
  }

  String sizeBadge(BentoItemState b) => b.height != null
      ? '${b.span} col · ${b.height!.round()}px'
      : '${b.span} col';

  void moveBox(BentoItemState box, int dir) {
    final vis = visible;
    final idx = vis.indexOf(box);
    final t = idx + dir;
    if (t < 0 || t >= vis.length) return;
    swapBoxes(box, vis[t]);
  }

  void swapBoxes(BentoItemState a, BentoItemState b) {
    if (identical(a, b)) return;
    final i = items.indexOf(a);
    final j = items.indexOf(b);
    items[i] = b;
    items[j] = a;
    saveLayout();
    notifyListeners();
  }

  void hideBox(BentoItemState box) {
    box.hidden = true;
    saveLayout();
    notifyListeners();
  }

  void restoreBox(BentoItemState box) {
    box.hidden = false;
    saveLayout();
    notifyListeners();
  }

  /// Rows of visible items packed by span (CSS grid auto-flow).
  List<List<BentoItemState>> rowsOf(List<BentoItemState> list) {
    final rows = <List<BentoItemState>>[];
    var row = <BentoItemState>[];
    var sum = 0;
    for (final it in list) {
      final s = spanOf(it);
      if (sum + s > cols && row.isNotEmpty) {
        rows.add(row);
        row = [];
        sum = 0;
      }
      row.add(it);
      sum += s;
    }
    if (row.isNotEmpty) rows.add(row);
    return rows;
  }

  /// JS normalize(): stretch last panel of any short row to fill 12 cols.
  void normalize(List<BentoItemState> list) {
    final rows = rowsOf(list);
    for (final r in rows) {
      final t = r.fold<int>(0, (a, e) => a + spanOf(e));
      if (t < cols && r.isNotEmpty) {
        r.last.span = spanOf(r.last) + (cols - t);
      }
    }
  }

  void resetLayout() {
    final map = {for (final b in items) b.id: b};
    items.clear();
    for (final id in defaultOrder) {
      final b = map[id];
      if (b == null) continue;
      b.hidden = false;
      b.span = b.defaultSpan;
      b.height = null;
      items.add(b);
    }
    saveLayout();
    notifyListeners();
  }

  Future<void> saveLayout() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final spans = <String, int>{};
      final heights = <String, int>{};
      final hidden = <String>[];
      final order = <String>[];
      for (final b in items) {
        order.add(b.id);
        spans[b.id] = spanOf(b);
        if (b.height != null) heights[b.id] = b.height!.round();
        if (b.hidden) hidden.add(b.id);
      }
      await prefs.setString(
          storageKey,
          jsonEncode({
            'order': order,
            'spans': spans,
            'heights': heights,
            'hidden': hidden
          }));
    } catch (_) {}
  }

  Future<void> loadLayout() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw == null) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final map = {for (final b in items) b.id: b};
      final order = data['order'];
      if (order is List) {
        final reordered = <BentoItemState>[];
        for (final id in order) {
          final b = map[id];
          if (b != null) reordered.add(b);
        }
        for (final b in items) {
          if (!reordered.contains(b)) reordered.add(b);
        }
        items
          ..clear()
          ..addAll(reordered);
      }
      final spans = data['spans'];
      if (spans is Map) {
        spans.forEach((k, v) {
          final b = map[k];
          if (b != null && v is int) b.span = v.clamp(minSpan, cols);
        });
      }
      final heights = data['heights'];
      if (heights is Map) {
        heights.forEach((k, v) {
          final b = map[k];
          if (b != null && v is num) b.height = v.toDouble().clamp(220, 680);
        });
      }
      final hidden = data['hidden'];
      if (hidden is List) {
        for (final id in hidden) {
          map[id]?.hidden = true;
        }
      }
      // One-time migration for layouts saved while the quick-switch
      // 'subscription' panel existed: it is dropped above (unknown
      // id), so stretch short rows (e.g. Servers alone at its old
      // 7-col span) back to full width instead of leaving a gap.
      if (order is List && order.contains('subscription')) {
        normalize(visible);
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> clearSaved() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(storageKey);
    } catch (_) {}
  }

  /// Snapshot/restore for cancel-safe drag.
  (List<String>, Map<String, int>, Map<String, double?>) snapshot() {
    return (
      items.map((e) => e.id).toList(),
      {for (final b in items) b.id: b.span},
      {for (final b in items) b.id: b.height},
    );
  }

  void restoreSnapshot(
      (List<String>, Map<String, int>, Map<String, double?>) s) {
    final map = {for (final b in items) b.id: b};
    items
      ..clear()
      ..addAll([
        for (final id in s.$1)
          if (map[id] != null) map[id]!
      ]);
    for (final b in items) {
      b.span = s.$2[b.id] ?? b.defaultSpan;
      b.height = s.$3[b.id];
    }
    notifyListeners();
  }
}

/// Dashed column guides shown while resizing/dragging (.bento-guides).
class _GuidesPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final gap = C.md;
    final unit = (size.width - 11 * gap) / BentoController.cols;
    final border = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..color = const Color(0x2993C5FD);
    // dashed border approximation: draw segments
    for (var i = 0; i < BentoController.cols; i++) {
      final x = i * (unit + gap);
      final rect = Rect.fromLTWH(x, 0, unit, size.height);
      canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(6)),
          Paint()..color = const Color(0x0B93C5FD));
      _dashedRect(canvas, rect, border);
    }
  }

  void _dashedRect(Canvas canvas, Rect r, Paint p) {
    void line(Offset a, Offset b) {
      final dx = b.dx - a.dx;
      final dy = b.dy - a.dy;
      final len = math.sqrt(dx * dx + dy * dy);
      const dash = 4.0;
      var t = 0.0;
      while (t < len) {
        final t2 = math.min(t + dash, len);
        canvas.drawLine(
          Offset(a.dx + dx * t / len, a.dy + dy * t / len),
          Offset(a.dx + dx * t2 / len, a.dy + dy * t2 / len),
          p,
        );
        t += dash * 2;
      }
    }

    line(Offset(r.left, r.top), Offset(r.right, r.top));
    line(Offset(r.right, r.top), Offset(r.right, r.bottom));
    line(Offset(r.right, r.bottom), Offset(r.left, r.bottom));
    line(Offset(r.left, r.bottom), Offset(r.left, r.top));
  }

  @override
  bool shouldRepaint(_GuidesPainter old) => false;
}

class BentoGrid extends StatefulWidget {
  final BentoController controller;
  final Map<String, Widget Function(BentoItemState)> builders;
  final bool reduceMotion;
  const BentoGrid(
      {super.key,
      required this.controller,
      required this.builders,
      this.reduceMotion = false});

  @override
  State<BentoGrid> createState() => BentoGridState();
}

class BentoGridState extends State<BentoGrid> {
  String? _dragId;
  int _ghostIndex = 0;
  bool _dragCancelling = false;
  (List<String>, Map<String, int>, Map<String, double?>)? _snap;

  BentoController get c => widget.controller;

  void _onDragStart(BentoItemState item) {
    _snap = c.snapshot();
    _dragId = item.id;
    _ghostIndex = c.visible.indexOf(item);
    _dragCancelling = false;
    c.onRobotReact?.call('start');
    setState(() {});
  }

  void _onDragMove(BentoItemState item, int visibleIndex) {
    if (_dragId != item.id) return;
    final vis = c.visible;
    final idx = visibleIndex.clamp(0, vis.length);
    if (idx == _ghostIndex) return;
    _ghostIndex = idx;
    // live preview: move item in the underlying list to ghost index + normalize
    final moving = vis.firstWhere((e) => e.id == item.id);
    final others = vis.where((e) => e.id != item.id).toList();
    others.insert(idx.clamp(0, others.length), moving);
    // rebuild items: visible in new order first is wrong for hidden interleaving;
    // keep it simple: c.items = others-in-order + hidden appended (JS keeps DOM order)
    final hidden = c.items.where((e) => e.hidden).toList();
    c.items
      ..clear()
      ..addAll(others)
      ..addAll(hidden);
    // normalize spans like place(d, idx, !outside)
    if (!_dragCancelling) {
      final rows = c.rowsOf(c.visible);
      for (final r in rows) {
        final t = r.fold<int>(0, (a, e) => a + c.spanOf(e));
        if (t < BentoController.cols && r.isNotEmpty) {
          // restore from snapshot first so repeated moves don't accumulate stretch
          for (final b in r) {
            b.span = _snap?.$2[b.id] ?? b.span;
          }
          final t2 = r.fold<int>(0, (a, e) => a + c.spanOf(e));
          if (t2 < BentoController.cols)
            r.last.span = c.spanOf(r.last) + (BentoController.cols - t2);
        }
      }
    }
    setState(() {});
    c.poke();
  }

  void _onDragEnd(BentoItemState item, {required bool cancelled}) {
    final wasMoved = _ghostIndex != (c.visible.indexOf(item));
    if (cancelled || _dragCancelling) {
      if (_snap != null) c.restoreSnapshot(_snap!);
      c.onRobotReact?.call('cancel');
    } else {
      c.saveLayout();
      c.onRobotReact?.call(wasMoved ? 'drop' : 'drop-same');
    }
    _dragId = null;
    _snap = null;
    _dragCancelling = false;
    setState(() {});
    c.poke();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            const gap = C.md;
            final unit = (width - 11 * gap) / 12;
            final rows = c.rowsOf(c.visible);
            final showGuides =
                c.customizing && (_dragId != null || c.resizingId != null);
            // CSS grid in a flex-1 container stretches rows to fill the
            // available height (align-items: stretch): distribute any
            // extra height equally over the rows.
            double rowHeight(List<BentoItemState> r) => r
                .map((e) => e.naturalHeight + (c.customizing ? 36 : 0))
                .fold<double>(0.0, (a, b) => a > b ? a : b);
            final naturalTotal =
                rows.fold<double>(0.0, (a, r) => a + rowHeight(r)) +
                    (rows.length > 1 ? (rows.length - 1) * gap : 0);
            final target = constraints.maxHeight.isFinite
                ? constraints.maxHeight
                : constraints.minHeight;
            final extra =
                (target - naturalTotal) / (rows.isEmpty ? 1 : rows.length);
            return Stack(
              clipBehavior: Clip.none,
              children: [
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var ri = 0; ri < rows.length; ri++) ...[
                      if (ri > 0) const SizedBox(height: gap),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (var ii = 0; ii < rows[ri].length; ii++) ...[
                            if (ii > 0) const SizedBox(width: gap),
                            SizedBox(
                              width: rows[ri][ii].span * unit +
                                  (rows[ri][ii].span - 1) * gap,
                              height:
                                  rowHeight(rows[ri]) + (extra > 0 ? extra : 0),
                              child: _buildPanel(rows[ri][ii], unit, gap),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
                if (showGuides)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: CustomPaint(painter: _GuidesPainter()),
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildPanel(BentoItemState item, double unit, double gap) {
    final isDragged = _dragId == item.id;
    final child = widget.builders[item.id]!(item);
    if (isDragged) {
      // .bento-ghost: dashed drop placeholder (move_to_inbox + "Drop here")
      return Container(
        constraints: BoxConstraints(minHeight: item.naturalHeight),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
              color: const Color(0xFF93C5FD).withValues(alpha: .6), width: 1.5),
          color: const Color(0xFF2563EB).withValues(alpha: .09),
        ),
        padding: const EdgeInsets.all(C.sm),
        child: const Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.move_to_inbox_outlined,
                size: 20, color: Color(0xFF93C5FD)),
            SizedBox(height: C.sm),
            Text('Drop here',
                style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: Color(0xFF93C5FD),
                    letterSpacing: 0.72)),
          ],
        ),
      );
    }

    Widget panel = child;
    if (c.customizing) {
      panel = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _customizeBar(item),
          const SizedBox(height: 4),
          Container(height: 1, color: C.primary.withValues(alpha: 0.25)),
          const SizedBox(height: C.xs),
          Expanded(child: child),
        ],
      );
    }

    Widget wrapped = panel;
    if (c.customizing) {
      // resize handles appear in customize mode
      wrapped = Stack(
        clipBehavior: Clip.none,
        children: [
          panel,
          // right edge (x)
          Positioned(
            top: 12,
            bottom: 12,
            right: -4,
            width: 10,
            child: _ResizeHandle(
              mode: 'x',
              item: item,
              unit: unit,
              gap: gap,
              controller: c,
              child: Container(
                  width: 4,
                  height: 40,
                  decoration: BoxDecoration(
                      color: C.primary.withValues(alpha: .4),
                      borderRadius: BorderRadius.circular(9999))),
            ),
          ),
          // bottom edge (y)
          Positioned(
            left: 12,
            right: 12,
            bottom: -4,
            height: 10,
            child: _ResizeHandle(
              mode: 'y',
              item: item,
              unit: unit,
              gap: gap,
              controller: c,
              child: Container(
                  height: 4,
                  width: 40,
                  decoration: BoxDecoration(
                      color: C.primary.withValues(alpha: .4),
                      borderRadius: BorderRadius.circular(9999))),
            ),
          ),
          // corner (xy)
          Positioned(
            right: -4,
            bottom: -4,
            width: 16,
            height: 16,
            child: _ResizeHandle(
              mode: 'xy',
              item: item,
              unit: unit,
              gap: gap,
              controller: c,
              child: Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  borderRadius:
                      const BorderRadius.only(bottomRight: Radius.circular(4)),
                  border: Border(
                    right: BorderSide(
                        color: C.primary.withValues(alpha: .6), width: 2),
                    bottom: BorderSide(
                        color: C.primary.withValues(alpha: .6), width: 2),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    // drag: grip handle (in customize bar) initiates immediate drag;
    // body grab via LongPressDraggable on the whole panel in customize mode.
    if (c.customizing) {
      final key = ValueKey('bento-${item.id}');
      // Capture the pre-drag panel: the DragTarget builder must NOT return
      // `wrapped` itself (that variable becomes the LongPressDraggable,
      // which would nest infinitely).
      final innerPanel = wrapped;
      wrapped = LongPressDraggable<BentoItemState>(
        key: key,
        data: item,
        delay: const Duration(milliseconds: 120),
        feedback: Material(
          color: Colors.transparent,
          child: Opacity(
            opacity: 0.97,
            child: Container(
              width: item.span * unit + (item.span - 1) * gap,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(C.rMd),
                boxShadow: [
                  BoxShadow(
                      color: const Color(0xD9000000),
                      blurRadius: 70,
                      offset: const Offset(0, 34),
                      spreadRadius: -14),
                  BoxShadow(
                      color: C.primary.withValues(alpha: .65),
                      blurRadius: 0,
                      spreadRadius: 1.5),
                ],
              ),
              child: child,
            ),
          ),
        ),
        onDragStarted: () => _onDragStart(item),
        onDraggableCanceled: (_, __) => _onDragEnd(item, cancelled: true),
        onDragEnd: (details) {
          if (details.wasAccepted) {
            _onDragEnd(item, cancelled: _dragCancelling);
          }
        },
        childWhenDragging: innerPanel,
        child: DragTarget<BentoItemState>(
          onWillAcceptWithDetails: (details) {
            _onDragMove(item, c.visible.indexOf(item));
            return true;
          },
          builder: (context, candidate, rejected) => innerPanel,
        ),
      );
    }

    // ring in customize mode (ring-1 ring-primary/40), resizing/squeezed shadows
    final ringColor = c.resizingId == item.id
        ? C.primary
        : (c.squeezedId == item.id
            ? const Color(0xFFFCD34D).withValues(alpha: .55)
            : (c.customizing ? C.primary.withValues(alpha: .40) : null));
    if (ringColor != null) {
      wrapped = Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(C.rMd),
          border: Border.all(color: ringColor),
        ),
        child: wrapped,
      );
    }

    // minHeight from vertical resize
    if (item.height != null) {
      wrapped = ConstrainedBox(
          constraints: BoxConstraints(minHeight: item.height!), child: wrapped);
    }

    return wrapped;
  }

  Widget _customizeBar(BentoItemState item) {
    return Row(
      children: [
        // grip is inside LongPressDraggable body; visual grip per JS bar
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.drag_indicator, size: 15, color: C.primary),
            const SizedBox(width: 6),
            Text(item.title.toUpperCase(), style: T.monoSm(color: C.primary)),
          ],
        ),
        const Spacer(),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: C.surfaceDim.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(C.rSm),
            border: Border.all(color: C.onSurfaceA(0.10)),
          ),
          child: Text(c.sizeBadge(item),
              style: T.monoSm(color: C.onSurfaceVariant)),
        ),
        const SizedBox(width: 4),
        _barButton(Icons.arrow_back, 'Move earlier', () => c.moveBox(item, -1)),
        _barButton(Icons.arrow_forward, 'Move later', () => c.moveBox(item, 1)),
        _barButton(
            Icons.visibility_off_outlined, 'Hide panel', () => c.hideBox(item),
            hoverColor: C.error),
      ],
    );
  }

  Widget _barButton(IconData icon, String label, VoidCallback onTap,
      {Color? hoverColor}) {
    return HoverBuilder(
      builder: (context, hovered) => GestureDetector(
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Container(
            width: 24,
            height: 24,
            decoration: BoxDecoration(
              color: hovered ? C.surfaceContainerHigh : Colors.transparent,
              borderRadius: BorderRadius.circular(C.rSm),
            ),
            alignment: Alignment.center,
            child: Icon(icon,
                size: 14,
                color:
                    hovered ? (hoverColor ?? C.onSurface) : C.onSurfaceVariant),
          ),
        ),
      ),
    );
  }
}

class _ResizeHandle extends StatefulWidget {
  final String mode;
  final BentoItemState item;
  final double unit;
  final double gap;
  final BentoController controller;
  final Widget child;
  const _ResizeHandle(
      {required this.mode,
      required this.item,
      required this.unit,
      required this.gap,
      required this.controller,
      required this.child});

  @override
  State<_ResizeHandle> createState() => _ResizeHandleState();
}

class _ResizeHandleState extends State<_ResizeHandle> {
  double _startDx = 0, _startDy = 0;
  double _startWidth = 0, _startHeight = 0;
  List<BentoItemState> _others = [];
  List<int> _otherStarts = [];

  void _onStart(DragStartDetails d) {
    final c = widget.controller;
    final item = widget.item;
    _startDx = d.globalPosition.dx;
    _startDy = d.globalPosition.dy;
    _startHeight = item.naturalHeight;
    // panel width from span
    _startWidth = item.span * widget.unit + (item.span - 1) * widget.gap;
    // row mates
    final rows = c.rowsOf(c.visible);
    List<BentoItemState> row = [];
    for (final r in rows) {
      if (r.contains(item)) row = r;
    }
    final idx = row.indexOf(item);
    final mates = row.where((e) => e != item).toList();
    final after = mates.where((e) => row.indexOf(e) > idx).toList();
    final before =
        mates.where((e) => row.indexOf(e) < idx).toList().reversed.toList();
    _others = [...after, ...before];
    _otherStarts = _others.map((e) => e.span).toList();
    c.resizingId = item.id;
    c.poke();
  }

  void _apply(int want) {
    final c = widget.controller;
    final item = widget.item;
    final maxSpan =
        BentoController.cols - BentoController.minSpan * _others.length;
    want = want.clamp(BentoController.minSpan, maxSpan);
    item.span = want;
    final spans = List<int>.from(_otherStarts);
    var excess =
        spans.fold<int>(0, (a, s) => a + s) - (BentoController.cols - want);
    if (excess > 0) {
      for (var i = 0; i < spans.length && excess > 0; i++) {
        final t = math.min(excess, spans[i] - BentoController.minSpan);
        spans[i] -= t;
        excess -= t;
      }
    } else if (excess < 0 && spans.isNotEmpty) {
      spans[0] = math.min(BentoController.cols, spans[0] - excess);
    }
    for (var i = 0; i < _others.length; i++) {
      _others[i].span =
          spans[i].clamp(BentoController.minSpan, BentoController.cols);
      c.squeezedId = spans[i] < _otherStarts[i] ? _others[i].id : c.squeezedId;
    }
    c.onRobotReact?.call('resize');
    c.poke();
  }

  void _onEnd() {
    final c = widget.controller;
    c.resizingId = null;
    c.squeezedId = null;
    c.saveLayout();
    c.poke();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onPanStart: _onStart,
      onPanUpdate: (d) {
        final item = widget.item;
        if (widget.mode == 'x' || widget.mode == 'xy') {
          final want =
              ((_startWidth + d.globalPosition.dx - _startDx + widget.gap) /
                      widget.unit)
                  .round();
          if (want != item.span) _apply(want);
        }
        if (widget.mode == 'y' || widget.mode == 'xy') {
          widget.controller
              .setHeight(item, _startHeight + d.globalPosition.dy - _startDy);
        }
      },
      onPanEnd: (_) => _onEnd(),
      onPanCancel: _onEnd,
      child: MouseRegion(
          cursor: SystemMouseCursors.resizeLeftRight,
          child: Center(child: widget.child)),
    );
  }
}
