import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme.dart';
import '../../l10n/labels.dart';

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
  double? height; // preferred height, bounded per panel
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

enum DashboardLayout { balanced, serversFirst, monitor, minimal }

// Keep the same panel objects (and their live widget state) across edits.
typedef _Layout
    = List<({BentoItemState item, int span, double? height, bool hidden})>;

class BentoController extends ChangeNotifier {
  static const storageKey = 'connective-bento-layout-v1';
  static const defaultOrder = ['connection', 'traffic', 'servers'];
  static const cols = 12;
  static const minSpan = 3;

  final List<BentoItemState> items;
  bool customizing = false;
  final _undo = <_Layout>[];
  final _redo = <_Layout>[];
  _Layout? _original;
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;
  _Layout _snapshot() => [
        for (final b in items)
          (item: b, span: b.span, height: b.height, hidden: b.hidden)
      ];

  void _remember() {
    if (!customizing) return;
    _redo.clear();
    if (_undo.length == 50) _undo.removeAt(0);
    _undo.add(_snapshot());
  }

  void _restore(_Layout snapshot) {
    items.clear();
    for (final entry in snapshot) {
      items.add(entry.item
        ..span = entry.span
        ..height = entry.height
        ..hidden = entry.hidden);
    }
    saveLayout();
    notifyListeners();
  }

  void undo() {
    if (!canUndo) return;
    _redo.add(_snapshot());
    _restore(_undo.removeLast());
  }

  void redo() {
    if (!canRedo) return;
    _undo.add(_snapshot());
    _restore(_redo.removeLast());
  }

  void cancelEdits() {
    if (_original case final original?) _restore(original);
    setCustomizing(false);
  }

  _Layout _preset(DashboardLayout layout) {
    final order = switch (layout) {
      DashboardLayout.serversFirst => ['servers', 'connection', 'traffic'],
      DashboardLayout.monitor => ['traffic', 'connection', 'servers'],
      _ => defaultOrder,
    };
    return [
      for (final id in order)
        (
          item: byId(id),
          span: layout == DashboardLayout.minimal && id == 'connection'
              ? cols
              : byId(id).defaultSpan,
          height: switch ((layout, id)) {
            (DashboardLayout.serversFirst, 'servers') => 520.0,
            (DashboardLayout.monitor, 'traffic' || 'connection') => 468.0,
            (DashboardLayout.minimal, 'connection') => 296.0,
            _ => null,
          },
          hidden: layout == DashboardLayout.minimal && id == 'traffic'
        )
    ];
  }

  bool matches(DashboardLayout layout) =>
      listEquals(_snapshot(), _preset(layout));

  void applyPreset(DashboardLayout layout) {
    if (matches(layout)) return;
    _remember();
    _restore(_preset(layout));
  }

  void commitSize(BentoItemState item, int span, double? height) {
    if (item.span == span && item.height == height) return;
    _remember();
    item.span = span;
    item.height = height;
    saveLayout();
    onRobotReact?.call('resize');
    notifyListeners();
  }

  Future<void> _saveQueue = Future<void>.value();

  /// robotReact('drop'|'resize')
  ValueChanged<String>? onRobotReact;

  BentoController(this.items);

  BentoItemState byId(String id) => items.firstWhere((e) => e.id == id);
  List<BentoItemState> get visible => items.where((e) => !e.hidden).toList();
  List<BentoItemState> get hiddenItems => items.where((e) => e.hidden).toList();

  int spanOf(BentoItemState b) => b.span.clamp(minSpan, cols);

  double minHeightOf(BentoItemState b) => switch (b.id) {
        'traffic' => 340,
        'servers' => 300,
        _ => 296,
      };

  /// Public notify for grid/handle code.
  void poke() => notifyListeners();

  bool get _isDefault =>
      items.length == defaultOrder.length &&
      items.indexed.every((entry) =>
          entry.$2.id == defaultOrder[entry.$1] &&
          !entry.$2.hidden &&
          entry.$2.height == null &&
          entry.$2.span == entry.$2.defaultSpan);

  void setCustomizing(bool v) {
    if (customizing != v) {
      _original = v ? _snapshot() : null;
      _undo.clear();
      _redo.clear();
    }
    customizing = v;
    // Leaving customize mode persists whatever the controls changed
    // (each control also saves on its own, so Done is a safety net,
    // never the only save).
    if (!v && !_isDefault) saveLayout();
    notifyListeners();
  }

  void setSpan(BentoItemState b, int span) {
    b.span = span.clamp(minSpan, cols);
    notifyListeners();
  }

  /// Width +/- buttons in the customize bar: the span applies
  /// immediately (rows repack around it) and persists.
  void resizeBox(BentoItemState box, int delta) {
    final next = (spanOf(box) + delta).clamp(minSpan, cols);
    if (next == spanOf(box)) return;
    commitSize(box, next, box.height);
  }

  void setHeight(BentoItemState b, double px) {
    b.height = px.clamp(minHeightOf(b), 680).roundToDouble();
    notifyListeners();
  }

  void resizeHeight(BentoItemState b, double delta, {bool persist = true}) {
    final next = ((b.height ?? b.defaultHeight) + delta)
        .clamp(minHeightOf(b), 680.0)
        .roundToDouble();
    if (next == b.naturalHeight) return;
    _remember();
    b.height = next;
    if (persist) saveLayout();
    onRobotReact?.call('resize');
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
    swapBoxes(box, vis[t]); // saves + notifies
    onRobotReact?.call('drop');
  }

  void swapBoxes(BentoItemState a, BentoItemState b) {
    if (identical(a, b)) return;
    _remember();
    final i = items.indexOf(a);
    final j = items.indexOf(b);
    items[i] = b;
    items[j] = a;
    saveLayout();
    notifyListeners();
  }

  void reorderBox(BentoItemState box, BentoItemState target) {
    final order = visible;
    final sourceIndex = order.indexOf(box);
    final targetIndex = order.indexOf(target);
    if (sourceIndex < 0 || targetIndex < 0 || box == target) return;
    _remember();
    order.removeAt(sourceIndex);
    order.insert(targetIndex, box);
    var cursor = 0;
    for (var i = 0; i < items.length; i++) {
      if (!items[i].hidden) items[i] = order[cursor++];
    }
    saveLayout();
    onRobotReact?.call('drop');
    notifyListeners();
  }

  void hideBox(BentoItemState box) {
    if (box.hidden || visible.length == 1) return;
    _remember();
    box.hidden = true;
    saveLayout();
    notifyListeners();
  }

  void restoreBox(BentoItemState box) {
    if (!box.hidden) return;
    _remember();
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
    _resetInMemory();
    saveLayout();
  }

  /// Reset and forget the saved layout in ONE prefs operation. (The
  /// old reset-then-clear sequence raced: reset's save could land
  /// after the clear and resurrect the pref.)
  Future<void> resetAndClear() async {
    _resetInMemory();
    _saveQueue = _saveQueue.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove(storageKey);
      } catch (_) {}
    });
    await _saveQueue;
  }

  void _resetInMemory() {
    if (!_isDefault) _remember();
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
    notifyListeners();
  }

  Future<void> saveLayout() {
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
    final snapshot = jsonEncode(
        {'order': order, 'spans': spans, 'heights': heights, 'hidden': hidden});
    _saveQueue = _saveQueue.then((_) async {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(storageKey, snapshot);
      } catch (_) {}
    });
    return _saveQueue;
  }

  Future<void> loadLayout() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw == null || customizing) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final map = {for (final b in items) b.id: b};
      final order = data['order'];
      if (order is List) {
        final reordered = <BentoItemState>[];
        for (final id in order) {
          final b = map[id];
          if (b != null && !reordered.contains(b)) reordered.add(b);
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
          if (b != null && v is num) {
            b.height = v.toDouble().clamp(minHeightOf(b), 680);
          }
        });
      }
      final hidden = data['hidden'];
      if (hidden is List) {
        for (final id in hidden) {
          map[id]?.hidden = true;
        }
      }
      if (visible.isEmpty) items.first.hidden = false;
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
}

/// Twelve-column bento grid with live reorder previews and grid-snapped
/// resize handles in customize mode. The panel's live widget remains the
/// same while its order and dimensions change.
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
  State<BentoGrid> createState() => _BentoGridState();
}

class _BentoGridState extends State<BentoGrid> {
  BentoController get c => widget.controller;
  BentoItemState? moving;
  BentoItemState? resizing;
  late Offset start;
  late Rect origin;
  final translation = ValueNotifier(Offset.zero);
  Map<BentoItemState, Rect> slots = {};
  int destination = 0;
  int span = 0;
  double? height;
  double pitch = 1;

  @override
  void dispose() {
    translation.dispose();
    super.dispose();
  }

  int minimum(BentoItemState item) {
    final pixels =
        switch (item.id) { 'servers' => 620, 'connection' => 378, _ => 340 };
    return ((pixels + C.md) / pitch).ceil().clamp(BentoController.minSpan, 12);
  }

  void begin(BentoItemState item, DragStartDetails details, bool resize) {
    if (moving != null || resizing != null) return;
    start = details.globalPosition;
    origin = slots[item]!;
    destination = c.visible.indexOf(item);
    span = ((origin.width + C.md) / pitch).round();
    height = item.height;
    translation.value = Offset.zero;
    setState(() {
      if (resize) {
        resizing = item;
      } else {
        moving = item;
      }
    });
  }

  void update(DragUpdateDetails details) {
    final delta = details.globalPosition - start;
    if (resizing case final item?) {
      final next = ((origin.width + C.md + delta.dx) / pitch)
          .round()
          .clamp(minimum(item), 12);
      final dy = (delta.dy / 24).round() * 24;
      final h = dy == 0
          ? item.height
          : (item.naturalHeight + dy).clamp(c.minHeightOf(item), 680.0);
      if (span != next || height != h) {
        setState(() {
          span = next;
          height = h;
        });
      }
    } else if (moving != null) {
      translation.value = delta;
      // Hit-test the original slots so animation cannot change the target.
      final point = (context.findRenderObject() as RenderBox)
          .globalToLocal(details.globalPosition);
      for (final entry in slots.entries) {
        if (entry.value.inflate(C.md / 2).contains(point)) {
          final index = c.visible.indexOf(entry.key);
          if (index != destination) setState(() => destination = index);
          break;
        }
      }
    }
  }

  void finish(bool commit) {
    final drag = moving, resize = resizing;
    setState(() {
      moving = null;
      resizing = null;
    });
    if (!commit) return;
    if (drag != null) {
      c.reorderBox(drag, c.visible[destination]);
    }
    if (resize != null) {
      c.commitSize(resize, span, height);
    }
  }

  Widget handle(BentoItemState item, Widget child, {bool resize = false}) =>
      MouseRegion(
          cursor: resize
              ? SystemMouseCursors.resizeDownRight
              : moving == item
                  ? SystemMouseCursors.grabbing
                  : SystemMouseCursors.grab,
          child: GestureDetector(
              key: Key('bento-${resize ? 'resize' : 'drag'}-${item.id}'),
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onPanStart: (d) => begin(item, d, resize),
              onPanUpdate: update,
              onPanEnd: (_) => finish(true),
              onPanCancel: () {
                if (moving == item || resizing == item) finish(false);
              },
              child: child));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: c,
      builder: (context, _) => LayoutBuilder(builder: (context, bounds) {
            pitch = (bounds.maxWidth + C.md) / 12;
            final order = c.visible;
            if (moving != null) {
              order.remove(moving);
              order.insert(destination, moving!);
            }
            final layout = <BentoItemState, Rect>{};
            var col = 0;
            double top = 0, bottom = 0;
            for (final item in order) {
              final columns = (resizing == item ? span : item.span)
                  .clamp(minimum(item), 12);
              if (col + columns > 12) {
                col = 0;
                top = bottom + C.md;
              }
              final h =
                  (resizing == item ? height : null) ?? item.naturalHeight;
              final rect = Rect.fromLTWH(col * pitch, top,
                  columns * pitch - C.md, h + (c.customizing ? 36 : 0));
              layout[item] = rect;
              if (rect.bottom > bottom) bottom = rect.bottom;
              col += columns;
            }
            if (moving == null && resizing == null) slots = layout;
            final duration = widget.reduceMotion ||
                    MediaQuery.disableAnimationsOf(context) ||
                    !c.customizing
                ? Duration.zero
                : const Duration(milliseconds: 160);
            final active = moving ?? resizing;
            if (active != null) {
              order.remove(active);
              order.add(active);
            }
            return SizedBox(
                height: bottom,
                width: bounds.maxWidth,
                child: Stack(clipBehavior: Clip.none, children: [
                  if (moving != null)
                    Positioned.fromRect(
                        rect: layout[moving]!,
                        child: Container(
                            key: const Key('bento-drop'),
                            decoration: BoxDecoration(
                                color: context.palette.accent
                                    .withValues(alpha: .12),
                                border: Border.all(
                                    color: context.palette.accent, width: 2),
                                borderRadius: BorderRadius.circular(C.rLg)))),
                  for (final item in order)
                    card(
                        item,
                        item == moving
                            ? origin.shift(translation.value)
                            : layout[item]!,
                        duration),
                ]));
          }));

  Widget card(BentoItemState item, Rect rect, Duration duration) {
    final drag = item == moving;
    final body = RepaintBoundary(child: widget.builders[item.id]!(item));
    final panel = Stack(fit: StackFit.expand, children: [
      Padding(
          padding: EdgeInsets.only(top: c.customizing ? 36 : 0), child: body),
      if (c.customizing) ...[
        Positioned(
            top: 0, left: 6, right: 4, height: 36, child: _customizeBar(item)),
        Positioned(
            bottom: 0,
            right: 0,
            child: handle(
                item,
                SizedBox.square(
                    dimension: 28,
                    child: AnimatedScale(
                        scale: resizing == item ? 1.2 : 1,
                        duration: duration,
                        curve: const Cubic(.2, .85, .3, 1.22),
                        child: Icon(Icons.south_east,
                            size: 16, color: context.palette.accent))),
                resize: true)),
      ]
    ]);
    return AnimatedPositioned(
        key: ValueKey(item.id),
        duration: drag ? Duration.zero : duration,
        curve: C.easeBento,
        left: rect.left,
        top: rect.top,
        width: rect.width,
        height: rect.height,
        child: ValueListenableBuilder(
            valueListenable: translation,
            child: AnimatedOpacity(
                duration: duration,
                curve: C.easeBento,
                opacity: drag ? 0.76 : 1,
                child: panel),
            builder: (context, offset, child) => Transform.translate(
                offset: drag
                    ? offset - (rect.topLeft - origin.topLeft)
                    : Offset.zero,
                child: child)));
  }

  Widget _customizeBar(BentoItemState item) {
    final effective = item.span.clamp(minimum(item), BentoController.cols);
    final vis = c.visible;
    final idx = vis.indexOf(item);

    Widget barButton(
        Key key, IconData icon, String tip, VoidCallback? onPressed) {
      return IconButton(
        key: key,
        tooltip: localized(context, tip),
        iconSize: 16,
        color: context.palette.textSecondary,
        disabledColor: context.palette.textSecondary.withValues(alpha: 0.35),
        style: IconButton.styleFrom(
          minimumSize: const Size(28, 28),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: onPressed,
        icon: Icon(icon),
      );
    }

    return Row(
      children: [
        Expanded(
            child: handle(
                item,
                Row(children: [
                  Icon(Icons.drag_indicator,
                      size: 18, color: context.palette.textSecondary),
                  const SizedBox(width: 4),
                  Expanded(
                      child: Text(localized(context, item.title).toUpperCase(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              T.labelSm(color: context.palette.textPrimary))),
                  Text(
                      '${resizing == item ? span : effective} ${localized(context, 'col')}',
                      style: T.monoSm(color: context.palette.textSecondary)),
                ]))),
        barButton(
            Key('bento-narrow-${item.id}'),
            Icons.chevron_left,
            'Make narrower',
            c.spanOf(item) > minimum(item)
                ? () => c.resizeBox(item, -1)
                : null),
        barButton(
            Key('bento-widen-${item.id}'),
            Icons.chevron_right,
            'Make wider',
            effective < BentoController.cols
                ? () => c.resizeBox(item, effective + 1 - item.span)
                : null),
        barButton(Key('bento-move-earlier-${item.id}'), Icons.arrow_back,
            'Move earlier', idx > 0 ? () => c.moveBox(item, -1) : null),
        barButton(
            Key('bento-move-later-${item.id}'),
            Icons.arrow_forward,
            'Move later',
            idx >= 0 && idx < vis.length - 1 ? () => c.moveBox(item, 1) : null),
        PopupMenuButton<int>(
          key: Key('bento-height-${item.id}'),
          tooltip: localized(context, 'Panel height'),
          icon: Icon(Icons.height,
              size: 16, color: context.palette.textSecondary),
          padding: EdgeInsets.zero,
          iconSize: 16,
          constraints: const BoxConstraints(minWidth: 160),
          onSelected: (px) =>
              c.commitSize(item, item.span, px == 0 ? null : px.toDouble()),
          itemBuilder: (_) => [
            for (final px in [
              0,
              c.minHeightOf(item).round(),
              400,
              480,
              560,
              680
            ])
              CheckedPopupMenuItem(
                  value: px,
                  checked: (item.height ?? 0) == px,
                  child:
                      Text(px == 0 ? localized(context, 'Default') : '$px px'))
          ],
        ),
        barButton(Key('bento-hide-${item.id}'), Icons.visibility_off_outlined,
            'Hide panel', vis.length > 1 ? () => c.hideBox(item) : null),
      ],
    );
  }
}
