import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../theme.dart';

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

  /// robotReact('drop'|'resize')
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
    // Leaving customize mode persists whatever the controls changed
    // (each control also saves on its own, so Done is a safety net,
    // never the only save).
    if (!v) saveLayout();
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
    box.span = next;
    saveLayout();
    onRobotReact?.call('resize');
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
    swapBoxes(box, vis[t]); // saves + notifies
    onRobotReact?.call('drop');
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
    _resetInMemory();
    saveLayout();
  }

  /// Reset and forget the saved layout in ONE prefs operation. (The
  /// old reset-then-clear sequence raced: reset's save could land
  /// after the clear and resurrect the pref.)
  Future<void> resetAndClear() async {
    _resetInMemory();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(storageKey);
    } catch (_) {}
  }

  void _resetInMemory() {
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
}
/// The bento grid: rows packed by span (12 cols), extra height
/// distributed over rows. In customize mode each panel gains a bar
/// of plain buttons — narrower/wider, move earlier/later, hide —
/// every one of which applies immediately and persists. (The old
/// long-press drag, ghost preview and 4px edge resize handles were
/// removed: they were effectively unusable and the grip was
/// decorative.)
class BentoGrid extends StatelessWidget {
  final BentoController controller;
  final Map<String, Widget Function(BentoItemState)> builders;
  final bool reduceMotion;
  const BentoGrid(
      {super.key,
      required this.controller,
      required this.builders,
      this.reduceMotion = false});

  BentoController get c => controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            const gap = C.md;
            final unit = (width - 11 * gap) / BentoController.cols;
            final rows = c.rowsOf(c.visible);
            // Rows stretch to fill the available height (align-items:
            // stretch in the original CSS grid): distribute any extra
            // height equally over the rows.
            double rowHeight(List<BentoItemState> r) => r
                .map((e) => e.naturalHeight + (c.customizing ? 40 : 0))
                .fold<double>(0.0, (a, b) => a > b ? a : b);
            final naturalTotal =
                rows.fold<double>(0.0, (a, r) => a + rowHeight(r)) +
                    (rows.length > 1 ? (rows.length - 1) * gap : 0);
            final target = constraints.maxHeight.isFinite
                ? constraints.maxHeight
                : constraints.minHeight;
            final extra =
                (target - naturalTotal) / (rows.isEmpty ? 1 : rows.length);
            return Column(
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
                          height: rowHeight(rows[ri]) + (extra > 0 ? extra : 0),
                          child: _buildPanel(rows[ri][ii]),
                        ),
                      ],
                    ],
                  ),
                ],
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildPanel(BentoItemState item) {
    final child = builders[item.id]!(item);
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
      panel = Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(C.rMd),
          border: Border.all(color: C.primary.withValues(alpha: .40)),
        ),
        child: panel,
      );
    }
    // minHeight from a previously saved vertical resize.
    if (item.height != null) {
      panel = ConstrainedBox(
          constraints: BoxConstraints(minHeight: item.height!), child: panel);
    }
    return panel;
  }

  Widget _customizeBar(BentoItemState item) {
    final vis = c.visible;
    final idx = vis.indexOf(item);

    Widget barButton(
        Key key, IconData icon, String tip, VoidCallback? onPressed) {
      return IconButton(
        key: key,
        tooltip: tip,
        iconSize: 16,
        color: C.onSurfaceVariant,
        disabledColor: C.onSurfaceVariant.withValues(alpha: 0.35),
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
        Flexible(
          child: Text(item.title.toUpperCase(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: T.monoSm(color: C.primary)),
        ),
        const SizedBox(width: C.sm),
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
        const Spacer(),
        barButton(
            Key('bento-narrow-${item.id}'),
            Icons.chevron_left,
            'Make narrower',
            c.spanOf(item) > BentoController.minSpan
                ? () => c.resizeBox(item, -1)
                : null),
        barButton(
            Key('bento-widen-${item.id}'),
            Icons.chevron_right,
            'Make wider',
            c.spanOf(item) < BentoController.cols
                ? () => c.resizeBox(item, 1)
                : null),
        barButton(Key('bento-move-earlier-${item.id}'), Icons.arrow_back,
            'Move earlier', idx > 0 ? () => c.moveBox(item, -1) : null),
        barButton(
            Key('bento-move-later-${item.id}'),
            Icons.arrow_forward,
            'Move later',
            idx >= 0 && idx < vis.length - 1
                ? () => c.moveBox(item, 1)
                : null),
        barButton(Key('bento-hide-${item.id}'),
            Icons.visibility_off_outlined, 'Hide panel', () => c.hideBox(item)),
      ],
    );
  }
}
