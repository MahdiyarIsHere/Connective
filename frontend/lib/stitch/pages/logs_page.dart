import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../state.dart';
import '../../l10n/labels.dart';
import '../../widgets/server_order.dart' show tr;
import '../theme.dart';
import '../widgets/common.dart';

class _Log {
  final String time;
  final String level; // ERROR | WARN | INFO
  final String message;
  const _Log(this.time, this.level, this.message);
  String get searchText => '$time $level $message';
}

/// Exact rows from code4.html #log-feed.
const _logRows = <_Log>[
  _Log('09:50:48', 'ERROR',
      'core: ERROR[4188] [703495887 0ms] connection: open connection to [2a00:1450:4025:402::54]:443 using outbound/direct[direct]: dial tcp [2a00:1450:4025:402::54]:443: connect: network is unreachable'),
  _Log('09:50:46', 'INFO',
      'core: INFO[4186] inbound/tun[tun-in]: accepted tcp 172.19.0.1:51422 -> 104.18.26.120:443 via outbound/vless[Netherlands-2]'),
  _Log('09:50:44', 'ERROR',
      'core: ERROR[4185] [819139 0ms] connection: open connection to [2a00:1450:4025:401::5f]:443 using outbound/direct[direct]: dial tcp [2a00:1450:4025:401::5f]:443: connect: network is unreachable'),
  _Log('09:50:12', 'WARN',
      'dns: WARN[4150] fallback to proxy-aware upstream 1.1.1.1:853 after local resolver timeout (240ms)'),
  _Log('09:49:42', 'ERROR',
      'core: ERROR[4123] [2150772779 0ms] connection: open connection to [2a00:1450:400e:80b::200e]:80 using outbound/direct[direct]: dial tcp [2a00:1450:400e:80b::200e]:80: connect: network is unreachable'),
  _Log('09:49:38', 'INFO',
      'router: INFO[4119] split-tunnel bypass matched process chromium-browser (pid 4821) -> outbound/direct'),
  _Log('09:49:36', 'ERROR',
      'core: ERROR[4117] [3047820539 5ms] connection: open connection to 192.168.1.101:8009 using outbound/direct[direct]: dial tcp 192.168.1.101:8009: connect: connection refused'),
  _Log('09:49:35', 'ERROR',
      'core: ERROR[4116] [1212156534 0ms] connection: open connection to [2a00:1450:4025:402::54]:443 using outbound/direct[direct]: dial tcp [2a00:1450:4025:402::54]:443: connect: network is unreachable'),
  _Log('09:49:29', 'INFO',
      'outbound/vless[Netherlands-2]: REALITY handshake completed in 97ms (sni=www.microsoft.com, fingerprint=chrome)'),
];

/// code4.html — Connective Logs.
class LogsPage extends StatefulWidget {
  final ConnectiveState state;
  final ValueChanged<int> onNavigate;
  const LogsPage({super.key, required this.state, required this.onNavigate});

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  // Explicit controller for the inner log list: without one, both the
  // list and this page's outer scroll view claim the primary
  // controller and the Scrollbar thumb binds to the outer (page)
  // position — decoration that drags nothing. Sharing one controller
  // between Scrollbar and ListView keeps thumb, wheel and drag in
  // agreement (same pattern on dashboard/routing inner lists).
  final ScrollController _logScroll = ScrollController();
  final TextEditingController _search = TextEditingController();
  String _level = 'all';
  bool _cleared = false;

  /// Identity key of the newest row at clear time. Post-clear rows
  /// are those BEFORE it in the newest-first list. (The old
  /// count-based marker hid every new row until their total
  /// exceeded the pre-clear count — potentially hundreds of rows.)
  String? _clearMarkerKey;

  bool get _isLive => widget.state.liveLogs != null;

  List<_Log> get _liveRows => [
        for (final r in widget.state.liveLogs ?? const <StitchLogRow>[])
          _Log(r.time, r.level, r.message),
      ];

  static String _rowKey(_Log r) => '${r.time}|${r.level}|${r.message}';

  /// Live rows (newest first) until cleared; after a clear, only
  /// rows newer than the clear marker show. Demo mode keeps the
  /// exact generated rows.
  List<_Log> get _rows {
    if (_isLive) {
      final rows = _liveRows;
      if (!_cleared || _clearMarkerKey == null) return rows;
      final idx = rows.indexWhere((r) => _rowKey(r) == _clearMarkerKey);
      if (idx < 0) return rows; // marker row itself was cleared out
      return rows.sublist(0, idx);
    }
    return _cleared ? const [] : _logRows;
  }

  void _filterLogs() => setState(() {});

  void _clearLogs() {
    final rows = _isLive ? _liveRows : const <_Log>[];
    setState(() {
      _clearMarkerKey = rows.isEmpty ? null : _rowKey(rows.first);
      _cleared = true;
    });
    widget.state.onClearLogs?.call();
  }

  void _copyLogs(List<_Log> visible) {
    Clipboard.setData(
        ClipboardData(text: visible.map((r) => r.searchText).join('\n')));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.state.onRefreshLogs?.call();
    });
  }

  @override
  void dispose() {
    _logScroll.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    final q = _search.text.trim().toLowerCase();
    final visibleLogs = _rows.where((r) {
      final matchesLvl = _level == 'all' || r.level == _level;
      final matchesQ = q.isEmpty || r.searchText.toLowerCase().contains(q);
      return matchesLvl && matchesQ;
    }).toList();

    return ConnectivePageShell(
      currentIndex: 3,
      title: 'Logs',
      state: widget.state,
      onNavigate: widget.onNavigate,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
        child: Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: DarkTextField(
                      controller: _search,
                      hint: localized(context, 'Filter logs'),
                      search: true,
                      keyboardType: TextInputType.text,
                      onChanged: (_) => _filterLogs(),
                    ),
                  ),
                  const SizedBox(width: C.md),
                  _levelSelect(),
                  const SizedBox(width: C.sm),
                  _iconButton(Icons.refresh, 'Refresh logs',
                      () => widget.state.onRefreshLogs?.call(),
                      hoverBorderPrimary: true),
                  const SizedBox(width: C.sm),
                  _iconButton(Icons.content_copy_outlined, 'Copy logs',
                      () => _copyLogs(visibleLogs),
                      hoverBorderPrimary: true),
                  const SizedBox(width: C.sm),
                  _iconButton(Icons.delete_outline, 'Clear logs', _clearLogs,
                      danger: true),
                ],
              ),
              const SizedBox(height: C.md),
              Row(
                children: [
                  Text(
                      localized(context,
                          'Secrets are redacted before they reach this view.'),
                      style: T.bodySm(color: context.palette.textSecondary)),
                  const Spacer(),
                  Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                          color: context.palette.success,
                          shape: BoxShape.circle)),
                  const SizedBox(width: C.xs),
                  Text(
                      (q.isNotEmpty || _level != 'all')
                          ? tr(
                              context,
                              'Filtered · ${visibleLogs.length} entries',
                              'فیلتر شده · ${visibleLogs.length} مورد')
                          : tr(context, 'Live · ${_rows.length} entries',
                              'زنده · ${_rows.length} مورد'),
                      style: T.monoSm(color: context.palette.textSecondary)),
                ],
              ),
              const SizedBox(height: C.md),
              Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Row(children: [
                    for (final field in const [
                      ('Time', 88.0),
                      ('Level', 84.0),
                      ('Message', 100.0)
                    ])
                      SizedBox(
                          width: field.$2,
                          child: Text(localized(context, field.$1),
                              style: T.labelLg(
                                  color: context.palette.textSecondary))),
                  ])),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                    color: context.palette.surfaceHover,
                    borderRadius: BorderRadius.circular(C.rDefault),
                    border: Border.all(color: context.palette.border),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(C.rDefault),
                    child: (_cleared && _rows.isEmpty)
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(C.lg),
                              child: Text(
                                  localized(context, 'Log buffer cleared'),
                                  style: T.monoSm(
                                      color: context.palette.textSecondary),
                                  textAlign: TextAlign.center),
                            ),
                          )
                        : ScrollbarTheme(
                            data: ScrollbarThemeData(
                              thumbColor: WidgetStateProperty.resolveWith(
                                  (states) =>
                                      states.contains(WidgetState.hovered)
                                          ? context.palette.textTertiary
                                          : context.palette.border),
                              thickness: WidgetStateProperty.all(6),
                              radius: const Radius.circular(6),
                            ),
                            child: Scrollbar(
                              controller: _logScroll,
                              child: ListView.separated(
                                controller: _logScroll,
                                itemCount: visibleLogs.length,
                                separatorBuilder: (_, __) => Container(
                                    height: 1, color: context.palette.border),
                                itemBuilder: (context, i) =>
                                    _logRow(visibleLogs[i]),
                              ),
                            ),
                          ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _levelSelect() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: C.md),
      decoration: BoxDecoration(
        color: context.palette.surfacePressed,
        borderRadius: BorderRadius.circular(C.rSm),
        border: Border.all(
            color: context.palette.textPrimary.withValues(alpha: 0.15)),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: _level,
          dropdownColor: context.palette.surfacePressed,
          style: T.labelLg(color: context.palette.textPrimary),
          icon: Icon(Icons.arrow_drop_down,
              color: context.palette.textSecondary, size: 18),
          items: [
            DropdownMenuItem(
                value: 'all', child: Text(localized(context, 'All'))),
            DropdownMenuItem(
                value: 'ERROR', child: Text(localized(context, 'Error'))),
            DropdownMenuItem(
                value: 'WARN', child: Text(localized(context, 'Warn'))),
            DropdownMenuItem(
                value: 'INFO', child: Text(localized(context, 'Info'))),
          ],
          onChanged: (v) {
            if (v == null) return;
            setState(() => _level = v);
            _filterLogs();
          },
        ),
      ),
    );
  }

  Widget _iconButton(IconData icon, String label, VoidCallback? onTap,
      {bool danger = false, bool hoverBorderPrimary = false}) {
    return HoverBuilder(
      builder: (context, hovered) => MotionTap(
        pressedScale: .88,
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Semantics(
            label: localized(context, label),
            button: true,
            child: AnimatedContainer(
              duration: motionDuration(context),
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: context.palette.surfacePressed.withValues(alpha: 0.85),
                shape: BoxShape.circle,
                border: Border.all(
                  color: hovered
                      ? (danger
                          ? context.palette.danger.withValues(alpha: 0.6)
                          : context.palette.accent.withValues(alpha: 0.6))
                      : context.palette.textPrimary.withValues(alpha: 0.15),
                ),
              ),
              alignment: Alignment.center,
              child: AnimatedRotation(
                  turns: hovered &&
                          icon == Icons.refresh &&
                          !MediaQuery.disableAnimationsOf(context)
                      ? .125
                      : 0,
                  duration: motionDuration(context, C.tabSlide),
                  curve: C.easeTabSlide,
                  child: Icon(icon,
                      size: 15,
                      color: hovered && danger
                          ? context.palette.danger
                          : (hovered
                              ? context.palette.textPrimary
                              : context.palette.textSecondary))),
            ),
          ),
        ),
      ),
    );
  }

  Widget _logRow(_Log log) {
    Color bg, fg, border;
    switch (log.level) {
      case 'ERROR':
        bg = context.palette.dangerTint;
        fg = context.palette.danger;
        border = context.palette.danger.withValues(alpha: 0.30);
      case 'WARN':
        bg = context.palette.accentTint;
        fg = context.palette.accent;
        border = context.palette.accent.withValues(alpha: 0.30);
      default:
        bg = context.palette.successTint;
        fg = context.palette.success;
        border = context.palette.success.withValues(alpha: 0.30);
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: C.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 76,
            child: Text(log.time,
                style: T.monoSm(color: context.palette.textSecondary)),
          ),
          const SizedBox(width: C.md),
          Container(
            width: 72,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: C.sm, vertical: 2),
            decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(C.rSm),
                border: Border.all(color: border)),
            child: Text(log.level, style: T.monoSm(color: fg)),
          ),
          const SizedBox(width: C.md),
          Expanded(
              child: Text(log.message,
                  style: T.monoSm(color: context.palette.textPrimary))),
        ],
      ),
    );
  }
}
