import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../l10n/labels.dart';
import '../state.dart';
import '../live_state.dart';
import '../../widgets/server_order.dart';
import '../../widgets/appearance_editor.dart';
import '../../theme/app_accent.dart';
import '../widgets/layout_toolbar.dart';
import '../../pages/tools_page.dart';
import '../theme.dart';
import '../widgets/bento.dart';
import '../widgets/common.dart';
import '../widgets/flags.dart';
import '../widgets/roaming_robot.dart';
import '../../widgets/connection_robot.dart';
import '../../widgets/dial_feedback.dart';
import '../../widgets/dismissible_notice.dart';
import '../../widgets/flip_stat.dart';
import '../../widgets/server_test_menu.dart';
import '../widgets/traffic_chart.dart';

class _Server {
  final String name;
  final int ms;
  final String flag;
  final bool offline;
  final String health;
  final int? score;
  bool fav;

  /// Live wiring: daemon server id ('' in demo) + protocol line.
  final String id;
  final String protocol;
  final String downloadLabel;

  /// Owning subscription id for the merged panel's sections (''
  /// = manual/demo bucket).
  final String subscriptionId;
  _Server(this.name, this.ms, this.flag,
      {required this.offline,
      this.health = 'healthy',
      this.score,
      required this.fav,
      this.id = '',
      this.protocol = 'VLESS / REALITY',
      this.downloadLabel = '',
      this.subscriptionId = ''});
  String get msText => offline || ms < 0 ? '---' : '$ms ms';
}

/// One collapsible subscription section in the merged Servers panel.
class _SubSection {
  final String id; // subscription id; '__manual__' / '__demo__' buckets
  final String name;
  final String detail;
  final String badge;
  final bool manual;
  final List<_Server> servers;
  const _SubSection({
    required this.id,
    required this.name,
    required this.detail,
    required this.badge,
    required this.servers,
    this.manual = false,
  });
}

/// code1.html — Connective Dashboard (bento cockpit).
class DashboardPage extends StatefulWidget {
  final ConnectiveState state;
  final ValueChanged<int> onNavigate;
  const DashboardPage(
      {super.key, required this.state, required this.onNavigate});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  // Own controller for the server list (see logs_page): a bare
  // Scrollbar here binds to the page's outer scroll position, so
  // its thumb drags the page instead of this list.
  final ScrollController _serverScroll = ScrollController();
  final ValueNotifier<Offset?> _pointer = ValueNotifier<Offset?>(null);
  final GlobalKey<ConnectionRobotState> _robotKey = GlobalKey();
  final GlobalKey<RoamingRobotOverlayState> _roamingKey = GlobalKey();
  final GlobalKey _dialKey = GlobalKey();
  final Map<String, GlobalKey> _panelKeys = {
    'connection': GlobalKey(),
    'traffic': GlobalKey(),
    'servers': GlobalKey(),
  };

  late final BentoController _bento = BentoController([
    BentoItemState(
        id: 'connection',
        title: 'Connection',
        defaultSpan: 5,
        defaultHeight: 352),
    BentoItemState(
        id: 'traffic',
        title: 'Live Traffic',
        defaultSpan: 7,
        defaultHeight: 352),
    // No suggestion/quick-switch panel: manual selection lives in the
    // Servers panel (subscriptions + manual servers). Servers takes
    // the full second row.
    BentoItemState(
        id: 'servers', title: 'Servers', defaultSpan: 12, defaultHeight: 454),
  ]);

  // live traffic stats (initial HTML values)
  String _statDown = '65.5 KB/s';
  String _statUp = '633.4 KB/s';
  Timer? _trafficTimer;
  final math.Random _rng = math.Random();

  // Sync subscription spin (650ms)
  bool _syncSpinning = false;
  Timer? _syncTimer;

  // connection toggle (480ms 'connecting')
  bool _toggling = false;
  // HTML initial hint is 'Connected — click to disconnect' (static DOM);
  // the JS renderConnectionState() rewrite to 'click button to ...'
  // only happens after the first toggle / node switch.
  Timer? _toggleTimer;

  // servers
  final List<_Server> _demoServers = [
    _Server('Netherlands-2', 97, 'nl', offline: false, fav: true),
    _Server('Turkey-1', 23, 'tr', offline: false, fav: true),
    _Server('Turkey-2', 23, 'tr', offline: false, fav: true),
    _Server('Germany-5', 24, 'de', offline: false, fav: true),
    _Server('Germany-6', 25, 'de', offline: false, fav: false),
    _Server('USA-2', 9999, 'us', offline: true, fav: false),
  ];

  /// Live rows from the adapter when available, demo list otherwise.
  List<_Server> get _servers {
    final live = s.liveServers;
    if (live == null) return _demoServers;
    return [
      for (final r in live)
        _Server(r.name, r.ms, r.flag,
            offline: r.offline,
            health: r.health,
            score: r.score,
            fav: r.fav,
            id: r.id,
            protocol: r.protocolLine,
            downloadLabel: r.downloadLabel,
            subscriptionId: r.subscriptionId),
    ];
  }

  String get _downText => s.isLive ? s.statDownText : _statDown;
  String get _upText => s.isLive ? s.statUpText : _statUp;
  final TextEditingController _search = TextEditingController();
  String _filter = 'all';

  /// Merged-panel expansion, materialized on first toggle from the
  /// default (active server's section, else first section). Null =
  /// nothing toggled yet.
  Set<String>? _expandedSubs;
  bool _demoSubDeleted = false;

  // dial extras driven by roaming robot
  bool _dialHidden = false;
  bool _toolboxOpen = false;
  double _lidDeg = 0;
  String? _dialBubble;
  bool _sweat = false;
  bool _dialFocus = false;
  bool _dialHovered = false;
  bool _dialPressed = false;

  ConnectiveState get s => widget.state;
  String get _dialStyle => switch (s) {
        StitchLiveState live => live.store.insights.dial,
        _ => 'robot',
      };

  @override
  void initState() {
    super.initState();
    _bento.onRobotReact = (kind) => s.reactToBento(kind);
    _bento.loadLayout();
    // Demo-only random traffic; live values come from the store via
    // the adapter (statDownText/statUpText) on every notify.
    if (!s.isLive) {
      _trafficTimer = Timer.periodic(const Duration(milliseconds: 1800), (_) {
        if (!s.isConnected || !mounted) return;
        final down = 48 + _rng.nextDouble() * 44;
        final up = 540 + _rng.nextDouble() * 210;
        setState(() {
          _statDown = '${down.toStringAsFixed(1)} KB/s';
          _statUp = '${up.toStringAsFixed(1)} KB/s';
        });
      });
    }
  }

  @override
  void dispose() {
    _bento.dispose();
    _trafficTimer?.cancel();
    _syncTimer?.cancel();
    _toggleTimer?.cancel();
    _serverScroll.dispose();
    _search.dispose();
    _pointer.dispose();
    super.dispose();
  }

  bool get _canToggle =>
      !_toggling && (!s.toggling || (s.isLive && !s.busyDisconnecting));

  void _toggleConnection() {
    if (!_canToggle) return;
    // Live: the store owns the state machine; the robot press is the
    // only local feedback (connecting chrome comes from robotMode).
    if (s.onToggleConnection != null) {
      _robotKey.currentState?.press();
      s.onToggleConnection!();
      return;
    }
    _toggling = true;
    _robotKey.currentState?.press();
    setState(() {
      s.robotMode = RobotMode.connecting;
    });
    s.poke();
    _toggleTimer = Timer(const Duration(milliseconds: 480), () {
      if (!mounted) return;
      _toggling = false;
      final next = !s.isConnected;
      setState(() {
        if (!next) {
          _statDown = '0.0 KB/s';
          _statUp = '0.0 KB/s';
        }
      });
      s.isConnected = next;
      s.robotMode = next ? RobotMode.connected : RobotMode.disconnected;
      s.poke();
    });
  }

  void _switchToNode(String name, String ms, String flag, {String id = ''}) {
    if (id.isNotEmpty && s.onServerConnect != null) {
      s.onServerConnect!(id);
      return;
    }
    s.switchToNode(name, ms, flag);
    setState(() {});
  }

  String get _modeHelperText {
    if (s is StitchLiveState &&
        !(s as StitchLiveState).store.hasManualSelection) {
      return localized(context, 'Select a server');
    }
    return tr(context, 'Manual — ${s.activeNode} pinned',
        'دستی · ${s.activeNode} انتخاب شده');
  }

  Widget _testMenu(List<_Server> rows, {bool compact = false, Key? key}) {
    final ids = rows.map((row) => row.id).toList();
    return ServerTestMenu(
      key: key,
      count: ids.length,
      color: context.palette.accent,
      compact: compact,
      onDelay: () => s.onDelayTest?.call(ids),
      onDownload: () => s.onDownloadTest?.call(ids),
      onStop: !compact && s.testingServers ? s.onCancelTests : null,
    );
  }

  void _syncSubscription() {
    if (s.onSyncSubscription != null) {
      s.onSyncSubscription!();
      return;
    }
    setState(() => _syncSpinning = true);
    _syncTimer?.cancel();
    _syncTimer = Timer(const Duration(milliseconds: 650), () {
      if (mounted) setState(() => _syncSpinning = false);
    });
  }

  // ---------------------------------------------------------- merged sections

  /// Subscription sections for the merged Servers panel: one per
  /// subscription (live), plus a manual bucket for servers with no
  /// (known) subscription. Demo synthesizes a single section.
  List<_SubSection> _sections() {
    final all = _servers;
    final liveSubs = s.liveSubscriptions;
    if (liveSubs == null) {
      if (_demoSubDeleted) return const [];
      return [
        _SubSection(
          id: '__demo__',
          name: s.liveSubscription?.name ?? 'شلنگگ',
          detail:
              s.liveSubscription?.detail ?? '18 servers · Expires Jan 9, 2027',
          badge: s.liveSubscription?.badgeLetter ?? 'ش',
          servers: all,
        ),
      ];
    }
    final sections = <_SubSection>[];
    final known = <String>{};
    for (final sub in liveSubs) {
      known.add(sub.subId);
      sections.add(_SubSection(
        id: sub.subId,
        name: sub.name,
        detail: sub.detail,
        badge: sub.badgeLetter,
        servers: [
          for (final srv in all)
            if (srv.subscriptionId == sub.subId) srv,
        ],
      ));
    }
    final manual = [
      for (final srv in all)
        if (!known.contains(srv.subscriptionId)) srv,
    ];
    if (manual.isNotEmpty) {
      sections.add(_SubSection(
        id: '__manual__',
        name: localized(context, 'Manual servers'),
        detail: '${manual.length} servers',
        badge: 'M',
        servers: manual,
        manual: true,
      ));
    }
    return sections;
  }

  String _defaultExpandedId(List<_SubSection> sections) {
    if (sections.isEmpty) return '';
    // Identity by server ID (names collide/rename; the old name
    // match also compared against a FRESH _servers list instance,
    // so sec.servers.contains(srv) could never be true and the
    // active section was never actually expanded by default).
    final activeId = s.activeServerId;
    if (activeId.isNotEmpty) {
      for (final sec in sections) {
        if (sec.servers.any((srv) => srv.id == activeId)) return sec.id;
      }
    }
    // Demo mode (rows have no ids): name fallback within the same
    // memoized list instance the sections were built from.
    for (final srv in _servers) {
      if (srv.name == s.activeNode) {
        for (final sec in sections) {
          if (sec.servers.contains(srv)) return sec.id;
        }
      }
    }
    return sections.first.id;
  }

  bool _sectionExpanded(_SubSection sec, List<_SubSection> sections) {
    // Searching/filtering forces matches open so results are visible.
    if (_search.text.trim().isNotEmpty || _filter != 'all') return true;
    final set = _expandedSubs ?? {_defaultExpandedId(sections)};
    return set.contains(sec.id);
  }

  void _toggleSection(_SubSection sec, List<_SubSection> sections) {
    setState(() {
      final set = {
        ...(_expandedSubs ?? {_defaultExpandedId(sections)})
      };
      if (!set.remove(sec.id)) set.add(sec.id);
      _expandedSubs = set;
    });
  }

  bool _serverVisible(_Server srv) {
    var matchesFilter = true;
    if (_filter == 'healthy') {
      matchesFilter = !srv.offline && srv.health == 'healthy';
    }
    if (_filter == 'favorites') matchesFilter = srv.fav;
    if (_filter == 'fastest') {
      matchesFilter = !srv.offline && srv.ms >= 0;
    }
    final q = _search.text.trim().toLowerCase();
    final matchesSearch = q.isEmpty ||
        '${srv.name} ${srv.protocol} ${srv.flag}'.toLowerCase().contains(q);
    return matchesFilter && matchesSearch;
  }

  @override
  Widget build(BuildContext context) {
    if (s case StitchLiveState live) {
      return ListenableBuilder(
          listenable: live.store.insights,
          builder: (context, _) => _dashboard(context));
    }
    return _dashboard(context);
  }

  Widget _dashboard(BuildContext context) {
    if (_dialStyle != 'robot' || MediaQuery.disableAnimationsOf(context)) {
      // An appearance change can stop a roaming animation mid-flight.
      _dialHidden = _toolboxOpen = _sweat = false;
      _lidDeg = 0;
      _dialBubble = null;
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        MouseRegion(
          onHover: (e) => _pointer.value = e.position,
          onExit: (_) => _pointer.value = null,
          child: ListenableBuilder(
            listenable: Listenable.merge([s, _bento]),
            builder: (context, _) {
              return ConnectivePageShell(
                currentIndex: 0,
                title: context.l10n.dashboardTitle,
                state: s,
                onNavigate: widget.onNavigate,
                headerActions: _headerActions(),
                child: SingleChildScrollView(
                  key: const Key('dash-scroll'),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _notices(),
                        if (_bento.customizing)
                          LayoutToolbar(_bento,
                              onAppearance: switch (s) {
                                StitchLiveState live => () => editAppearance(
                                    context, live.store.insights),
                                _ => null,
                              }),
                        BentoGrid(
                          controller: _bento,
                          builders: {
                            'connection': (_) => _connectionPanel(),
                            'traffic': (_) => _trafficPanel(),
                            'servers': (_) => _serversPanel(),
                          },
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        if (!MediaQuery.disableAnimationsOf(context) && _dialStyle == 'robot')
          Positioned.fill(
            child: RoamingRobotOverlay(
              key: _roamingKey,
              dialKey: _dialKey,
              panelKeys: _panelKeys,
              onDialHidden: (hidden) {
                if (mounted) setState(() => _dialHidden = hidden);
              },
              onToolbox: (open, lid) {
                if (mounted) {
                  setState(() {
                    _toolboxOpen = open;
                    _lidDeg = lid;
                  });
                }
              },
              onDialReaction: (bubble, sweat) {
                if (mounted) {
                  setState(() {
                    _dialBubble = bubble;
                    _sweat = sweat;
                  });
                }
              },
            ),
          ),
      ],
    );
  }

  /// Live-only notices above the grid (backend down, foreign TUN,
  /// pending reconnect, last error). Zero footprint in demo and in
  /// the quiet connected state. The update sign is NOT here: the
  /// shared shell (ConnectivePageShell) hangs it on every tab.
  Widget _notices() {
    if (!s.isLive) return const SizedBox.shrink();
    final out = <Widget>[];

    // lastError itself is rendered by the shared shell banner
    // (bug47) on every tab — not duplicated here.
    if (!s.backendAlive) {
      out.add(_notice(
        icon: Icons.cloud_off_outlined,
        color: context.palette.accent,
        message: 'Backend unavailable — showing last known state.',
        actionLabel: 'Retry',
        onAction: s.onReconnect,
      ));
    }
    if (s.foreignTunText.isNotEmpty) {
      out.add(_notice(
        icon: Icons.warning_amber,
        color: context.palette.accent,
        message:
            'Another VPN tunnel (${s.foreignTunText}) is active. Connecting may conflict — the backend will fail safely rather than corrupt routes.',
      ));
    }
    if (s.routingPendingReconnect) {
      out.add(_notice(
        icon: Icons.settings_backup_restore,
        color: context.palette.accent,
        message:
            'Routing changes are saved but not active yet — reconnect to apply them.',
        actionLabel: 'Reconnect',
        actionKey: const Key('routing-reconnect-button'),
        onAction: s.onReconnectToApply,
      ));
    }
    if (out.isEmpty) return const SizedBox.shrink();
    return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch, children: out);
  }

  Widget _notice({
    required IconData icon,
    required Color color,
    required String message,
    String? actionLabel,
    Key? actionKey,
    VoidCallback? onAction,
  }) {
    return DismissibleNotice(
        key: ValueKey(message),
        builder: (close) => Container(
              margin: const EdgeInsets.only(bottom: C.md),
              padding:
                  const EdgeInsets.symmetric(horizontal: C.md, vertical: C.sm),
              decoration: BoxDecoration(
                color: context.palette.surfaceHover.withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(C.rDefault),
                border: Border.all(color: color.withValues(alpha: 0.40)),
              ),
              child: Row(
                children: [
                  Icon(icon, size: 16, color: color),
                  const SizedBox(width: C.sm),
                  Expanded(
                      child: Text(localized(context, message),
                          style: T.bodySm(color: context.palette.textPrimary))),
                  if (actionLabel != null) ...[
                    const SizedBox(width: C.sm),
                    GestureDetector(
                      key: actionKey,
                      onTap: onAction,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: Text(localized(context, actionLabel),
                            style: T.labelLg(color: context.palette.accent)),
                      ),
                    ),
                  ],
                  close,
                ],
              ),
            ));
  }

  List<Widget> _headerActions() {
    final actions = <Widget>[];
    if (s case StitchLiveState live) {
      actions.add(SizedBox.square(
          dimension: 32,
          child: IconButton(
              padding: EdgeInsets.zero,
              iconSize: 18,
              tooltip: tr(context, 'Tools & insights', 'ابزارها و آمار'),
              onPressed: () => openTools(context, live.store),
              icon: const Icon(Icons.insights))));
    }
    // hidden boxes bar (renderHiddenBar chips)
    for (final b in _bento.hiddenItems) {
      actions.add(
        GestureDetector(
          onTap: () => _bento.restoreBox(b),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Tooltip(
              message: localized(context, 'Show panel'),
              child: Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: C.sm, vertical: C.xs),
                decoration: BoxDecoration(
                  color: context.palette.surfacePressed.withValues(alpha: 0.9),
                  borderRadius: BorderRadius.circular(C.rDefault),
                  border: Border.all(
                      color: context.palette.accent.withValues(alpha: 0.40)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.visibility_outlined,
                        size: 13, color: context.palette.accent),
                    const SizedBox(width: 4),
                    Text(localized(context, b.title),
                        style: T.labelSm(color: context.palette.accent)),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    if (_bento.customizing) {
      actions.add(
        PillButton(
          label: 'Reset',
          icon: Icons.restart_alt,
          iconColor: context.palette.textSecondary,
          iconSize: 15,
          onPressed: () {
            // Single atomic reset+clear (no save/remove race).
            _bento.resetAndClear();
          },
        ),
      );
    }
    // Customize / Done toggle
    actions.add(
      HoverBuilder(
        builder: (context, hovered) {
          final active = _bento.customizing;
          return GestureDetector(
            onTap: () => _bento.setCustomizing(!active),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: AnimatedScale(
                scale: 1,
                duration: C.stateChange,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: C.md, vertical: 6),
                  decoration: BoxDecoration(
                    color: active
                        ? context.palette.accent
                        : context.palette.surfaceHover.withValues(alpha: 0.75),
                    borderRadius: BorderRadius.circular(C.rDefault),
                    border: Border.all(
                        color: active
                            ? context.palette.accent.withValues(alpha: 0.60)
                            : (hovered
                                ? context.palette.accent.withValues(alpha: 0.6)
                                : context.palette.textPrimary
                                    .withValues(alpha: 0.15))),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                          active
                              ? Icons.check
                              : Icons.dashboard_customize_outlined,
                          size: 15,
                          color: active
                              ? context.palette.onAccent
                              : context.palette.accent),
                      const SizedBox(width: C.xs),
                      Text(localized(context, active ? 'Done' : 'Customize'),
                          style: T.labelLg(
                              color: active
                                  ? context.palette.onAccent
                                  : context.palette.textSecondary)),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
    return actions;
  }

  Widget _panelWithKey(String id, Widget child) =>
      KeyedSubtree(key: _panelKeys[id], child: child);

  // ---------------------------------------------------------------- connection
  Widget _connectionPanel() {
    final t = context.palette;
    return _panelWithKey(
        'connection',
        Panel(
            padding: const EdgeInsets.all(14),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: _dial()),
                  Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 12),
                      child: Row(children: [
                        FlagView(code: s.activeFlag, width: 30),
                        const SizedBox(width: 12),
                        Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                              Text(
                                  s.activeServerId.isEmpty && s.isLive
                                      ? tr(context, 'No server', 'بدون سرور')
                                      : s.activeNode,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: T.headlineMd(color: t.textPrimary)),
                              Text(
                                  s.isLive
                                      ? s.activeProtocolLine
                                      : 'VLESS / REALITY · EU-West',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: T.bodySm(color: t.textSecondary)),
                            ])),
                        const SizedBox(width: 8),
                        _latencyChip(),
                      ])),
                ])));
  }

  Widget _latencyChip() {
    return Tooltip(
      preferBelow: false,
      message:
          "Latency Breakdown\n${s.isLive ? s.latencyBreakdownText : 'TCP: 42 ms · TLS: 55 ms'}",
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: C.xs),
        decoration: BoxDecoration(
          color: context.palette.surfaceHover.withValues(alpha: 0.80),
          borderRadius: BorderRadius.circular(C.rSm),
          border: Border.all(color: context.palette.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                  color: s.isConnected
                      ? context.palette.success
                      : context.palette.textTertiary,
                  shape: BoxShape.circle),
            ),
            const SizedBox(width: C.xs),
            FlipStat(s.activeMs,
                style: T.monoMd(
                    color: s.isConnected
                        ? context.palette.success
                        : context.palette.textSecondary)),
          ],
        ),
      ),
    );
  }

  Widget _dial() {
    final busy = s.toggling || _toggling;
    final connected = s.isConnected;
    final action = busy
        ? ((s.isLive ? s.busyDisconnecting : connected)
            ? 'Disconnecting…'
            : s.isLive
                ? 'Cancel'
                : 'Connecting…')
        : connected
            ? 'Disconnect'
            : 'Connect';
    final pose = switch (s.robotMode) {
      RobotMode.connected => RobotPose.connected,
      RobotMode.connecting => RobotPose.connecting,
      RobotMode.disconnected => RobotPose.disconnected
    };
    final dark = Theme.of(context).brightness == Brightness.dark;
    final dialAccent = switch (s) {
      StitchLiveState live =>
        AppAccent.fromKey(live.store.insights.value('accent')).dark,
      _ => AppAccent.blue.dark,
    };
    final ink = dark ? const Color(0xff202f45) : const Color(0xff192e4c);
    final button = Semantics(
        button: true,
        enabled: _canToggle,
        label: '${localized(context, action)} · ${s.activeNode}',
        excludeSemantics: true,
        onTap: _canToggle ? _toggleConnection : null,
        child: FocusableActionDetector(
          enabled: _canToggle,
          mouseCursor: _canToggle
              ? SystemMouseCursors.click
              : SystemMouseCursors.progress,
          onShowFocusHighlight: (value) => setState(() => _dialFocus = value),
          onShowHoverHighlight: (value) => setState(() => _dialHovered = value),
          actions: {
            ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
              _toggleConnection();
              return null;
            })
          },
          child: GestureDetector(
            key: const Key('connect-button'),
            behavior: HitTestBehavior.opaque,
            onTap: _canToggle ? _toggleConnection : null,
            onTapDown: (_) => setState(() => _dialPressed = true),
            onTapUp: (_) => setState(() => _dialPressed = false),
            onTapCancel: () => setState(() => _dialPressed = false),
            onLongPress: () => _roamingKey.currentState?.triggerEscape('paint'),
            child: AnimatedScale(
                scale: _dialPressed && !MediaQuery.disableAnimationsOf(context)
                    ? .96
                    : 1,
                duration: motionDuration(
                    context,
                    _dialPressed
                        ? const Duration(milliseconds: 80)
                        : const Duration(milliseconds: 320)),
                curve: _dialPressed ? Curves.easeOut : Curves.easeOutBack,
                child: AnimatedContainer(
                    key: _dialKey,
                    duration: motionDuration(context),
                    decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _dialHovered
                            ? const Color(0xff19365b)
                            : const Color(0xff10223c),
                        border: Border.all(
                            width: 2,
                            color: _dialFocus
                                ? Colors.white
                                : connected
                                    ? const Color(0xff68dfbb)
                                    : dialAccent)),
                    child: Stack(
                        clipBehavior: Clip.none,
                        alignment: Alignment.center,
                        children: [
                          Positioned.fill(
                              child: Padding(
                                  padding: const EdgeInsets.all(5),
                                  child: DecoratedBox(
                                      decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                              color: Colors.white12))))),
                          Positioned.fill(
                            child:
                                DialFeedback(busy: busy, connected: connected),
                          ),
                          if (_dialStyle != 'robot')
                            Align(
                                alignment: const Alignment(0, -.3),
                                child: FractionallySizedBox(
                                    widthFactor: .4,
                                    heightFactor: .4,
                                    child: FittedBox(
                                        child: Icon(dialIcon(_dialStyle),
                                            color: dialAccent))))
                          else
                            Positioned.fill(
                                child: FractionallySizedBox(
                                    widthFactor: .74,
                                    heightFactor: .74,
                                    alignment: const Alignment(0, -.58),
                                    child: Visibility(
                                        visible: !_dialHidden,
                                        maintainState: true,
                                        child: ConnectionRobot(
                                            key: _robotKey,
                                            pose: pose,
                                            pressed: _dialPressed,
                                            hovered: _dialHovered || _dialFocus,
                                            pointer: _pointer,
                                            events: s.bentoEvent,
                                            sweat: _sweat ||
                                                s.errorText != null)))),
                          Align(
                              alignment: const Alignment(0, .67),
                              child: FractionallySizedBox(
                                  widthFactor: .61,
                                  child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (_dialStyle == 'robot') ...[
                                              const Icon(
                                                  Icons
                                                      .power_settings_new_rounded,
                                                  size: 15,
                                                  color: Colors.white),
                                              const SizedBox(width: 5)
                                            ],
                                            Text(localized(context, action),
                                                style: T.labelLg(
                                                    color: Colors.white))
                                          ])))),
                          if (_dialBubble != null)
                            Positioned(
                                top: -10,
                                left: 0,
                                right: 0,
                                child: Center(
                                    child: Text(_dialBubble!,
                                        style: T.monoSm(color: Colors.white)))),
                          Positioned(
                              bottom: 0,
                              right: 0,
                              child: IgnorePointer(
                                  child: DialToolbox(
                                      open: _toolboxOpen, lidDeg: _lidDeg))),
                        ]))),
          ),
        ));
    return Container(
        padding: const EdgeInsets.fromLTRB(18, 12, 12, 12),
        decoration:
            BoxDecoration(color: ink, borderRadius: BorderRadius.circular(11)),
        child: Row(children: [
          Expanded(
              child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(children: [
                      Icon(
                          connected
                              ? Icons.verified_user_outlined
                              : Icons.shield_outlined,
                          color: connected
                              ? const Color(0xff68ebc2)
                              : const Color(0xffbcd3f4),
                          size: 17),
                      const SizedBox(width: 7),
                      Text(localized(context, 'Connection'),
                          style: T.labelLg(color: const Color(0xffbcd3f4)))
                    ])),
                const SizedBox(height: 8),
                FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                        localized(
                            context, connected ? 'Connected' : 'Disconnected'),
                        style: T.headlineLg(color: Colors.white))),
                Text(_modeHelperText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: T.bodySm(color: const Color(0xffc0cee0))),
              ])),
          const SizedBox(width: 8),
          Expanded(
              child: Center(
                  child: ConstrainedBox(
                      constraints:
                          const BoxConstraints(maxHeight: 200, maxWidth: 200),
                      child: AspectRatio(aspectRatio: 1, child: button)))),
        ]));
  }

  // ------------------------------------------------------------------- traffic
  Widget _trafficPanel() {
    return _panelWithKey(
      'traffic',
      Panel(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final t = context.palette;
                return Row(children: [
                  const Expanded(
                      child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: SectionHeading(
                                  Icons.show_chart_rounded, 'Live Traffic')))),
                  if (constraints.maxWidth > 600) ...[
                    _legendDot(t.chartDown, 'Download'),
                    const SizedBox(width: 16),
                    _legendDot(t.chartUp, 'Upload'),
                    const SizedBox(width: 18),
                  ],
                  Text(localized(context, s.isConnected ? 'Live' : 'Paused'),
                      style: T.labelSm(
                          color: s.isConnected ? t.success : t.textSecondary)),
                ]);
              },
            ),
            const SizedBox(height: 16),
            Expanded(child: _chartBox()),
            const SizedBox(height: 16),
            Divider(height: 1, color: context.palette.border),
            const SizedBox(height: 14),
            _statCards(),
          ],
        ),
      ),
    );
  }

  Widget _legendDot(Color c, String label, {bool showLabel = true}) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
        if (showLabel) ...[
          const SizedBox(width: C.xs),
          Text(localized(context, label),
              style: T.bodySm(color: context.palette.textSecondary)),
        ],
      ],
    );
  }

  static const _settle = Cubic(.2, .85, .3, 1.22);

  Duration _feedbackDuration(BuildContext context, {bool spring = false}) =>
      MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : spring
              ? const Duration(milliseconds: 240)
              : C.stateChange;

  Widget _statCard(String label, String value, Color color) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(localized(context, label),
                style: T.bodySm(color: context.palette.textSecondary)),
            const SizedBox(height: 2),
            FittedBox(
                fit: BoxFit.scaleDown,
                child: FlipStat(value, style: T.monoLg(color: color))),
          ]);

  Widget _statCards() {
    final cards = [
      _statCard('Downlink', _downText, context.palette.chartDown),
      _statCard('Uplink', _upText, context.palette.chartUp),
      _statCard('Session', s.isLive ? s.sessionText : '1.82 GB',
          context.palette.textPrimary),
      _statCard('Uptime', s.isLive ? s.uptimeText : '1h 09m',
          context.palette.textPrimary),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final perRow = constraints.maxWidth >= 480 ? 4 : 2;
        final rows = <Widget>[];
        for (var i = 0; i < cards.length; i += perRow) {
          final slice = cards.sublist(i, math.min(i + perRow, cards.length));
          rows.add(SizedBox(
              height: 46,
              child: Row(
                children: [
                  for (var j = 0; j < slice.length; j++) ...[
                    if (j > 0)
                      VerticalDivider(width: 24, color: context.palette.border),
                    Expanded(child: slice[j]),
                  ],
                ],
              )));
        }
        return Column(children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const SizedBox(height: C.sm),
            rows[i]
          ]
        ]);
      },
    );
  }

  Widget _chartAxisLabel(String text) => Text(text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textAlign: TextAlign.right,
      style: T.monoSm(color: context.palette.textSecondary));

  /// Evenly spaced subset of [labels] (at most [maxCount], ends kept)
  /// so the x-axis fits the plot width instead of overflowing it.
  List<String> _pickTimeLabels(List<String> labels, int maxCount) {
    if (labels.length <= maxCount) return labels;
    if (maxCount <= 1) return [labels.first];
    final out = <String>[];
    for (var i = 0; i < maxCount; i++) {
      final idx = (i * (labels.length - 1) / (maxCount - 1)).round();
      if (out.isEmpty || out.last != labels[idx]) out.add(labels[idx]);
    }
    return out;
  }

  Widget _chartBox() {
    // Fixed axis column: y labels and x labels share the exact same
    // axis width + gap, so the x labels always align with (and stay
    // inside) the plot area at any panel width.
    const axisWidth = 76.0;
    final times = s.chartTimeLabels;
    final labels = s.isLive
        ? (times.isEmpty ? const ['00:00:00'] : times)
        : const ['13:19:44', '13:20:04', '13:20:23', '13:20:43'];
    return Container(
      key: const Key('dash-chart-box'),

      // Nothing (lines, labels, tooltip) may paint outside the card.
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(color: context.palette.surface),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final plotWidth = constraints.maxWidth - axisWidth - C.sm;
          // ~62px per HH:mm:ss label; drop middle labels when narrow.
          final maxLabels =
              (plotWidth / 62).floor().clamp(1, math.min(4, labels.length));
          final shown = _pickTimeLabels(labels, maxLabels.toInt());
          return Column(
            children: [
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: axisWidth,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          _chartAxisLabel(
                              s.isLive ? s.chartAxisTopText : '5.0 MB/s'),
                          _chartAxisLabel(
                              s.isLive ? s.chartAxisMidText : '2.5 MB/s'),
                          _chartAxisLabel('0 B/s'),
                        ],
                      ),
                    ),
                    const SizedBox(width: C.sm),
                    Expanded(
                        child: TrafficChart(
                            key: const Key('dash-traffic-chart'),
                            connected: s.isConnected,
                            live: s.isLive,
                            times: times,
                            upValues: s.chartUpValues,
                            downValues: s.chartDownValues)),
                  ],
                ),
              ),
              Container(height: 1, color: context.palette.border),
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  children: [
                    const SizedBox(width: axisWidth + C.sm),
                    for (var i = 0; i < shown.length; i++)
                      Expanded(
                        child: Align(
                          alignment: i == 0
                              ? Alignment.centerLeft
                              : (i == shown.length - 1
                                  ? Alignment.centerRight
                                  : Alignment.center),
                          child: Text(shown[i],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: T.monoSm(
                                  color: context.palette.textSecondary)),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _subAction({
    required Key key,
    required IconData icon,
    required String tip,
    required VoidCallback? onTap,
    bool danger = false,
    bool spinning = false,
  }) {
    return HoverBuilder(
      builder: (context, hovered) => GestureDetector(
        key: key,
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Tooltip(
            message: localized(context, tip),
            child: Container(
              width: 28,
              height: 28,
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
              child: _SpinningIcon(
                  icon: icon,
                  spinning: spinning,
                  size: 13,
                  color: hovered
                      ? (danger
                          ? context.palette.danger
                          : context.palette.textPrimary)
                      : context.palette.textSecondary),
            ),
          ),
        ),
      ),
    );
  }

  /// Collapsible subscription header for the merged Servers panel:
  /// tap anywhere toggles expansion; Update / Test all / Delete sit
  /// beside the name and never toggle (inner detectors win the arena).
  Widget _subHeader(
      _SubSection sec, List<_SubSection> sections, bool expanded) {
    final syncing =
        sec.manual ? false : (s.isLive ? s.syncingSubscription : _syncSpinning);
    return HoverBuilder(
      key: ValueKey(('section', sec.id)),
      builder: (context, hovered) => GestureDetector(
        key: Key('dash-sub-header-${sec.id}'),
        onTap: () => _toggleSection(sec, sections),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: _feedbackDuration(context),
            curve: C.easeStateChange,
            padding:
                const EdgeInsets.symmetric(horizontal: C.md, vertical: C.sm),
            decoration: BoxDecoration(
              color: context.palette.surfaceHover
                  .withValues(alpha: hovered ? 0.85 : 0.60),
              borderRadius: BorderRadius.circular(C.rDefault),
              border: Border.all(
                  color: hovered
                      ? context.palette.accent.withValues(alpha: 0.6)
                      : context.palette.border),
            ),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: context.palette.surfacePressed,
                    borderRadius: BorderRadius.circular(C.rSm),
                    border: Border.all(
                        color: context.palette.textPrimary
                            .withValues(alpha: 0.15)),
                  ),
                  alignment: Alignment.center,
                  child: Text(sec.badge,
                      style: T.titleMd(color: context.palette.accent)),
                ),
                const SizedBox(width: C.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(sec.name,
                          style: T.titleMd(color: context.palette.textPrimary),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                      Text(localized(context, sec.detail),
                          style: T.monoSm(color: context.palette.textSecondary),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                    ],
                  ),
                ),
                if (!sec.manual) ...[
                  _subAction(
                    key: Key('dash-sub-update-${sec.id}'),
                    icon: Icons.sync,
                    tip: 'Update subscription',
                    spinning: syncing,
                    onTap: () {
                      final cb = s.onSubscriptionUpdate;
                      if (cb != null) {
                        cb(sec.id);
                      } else {
                        _syncSubscription();
                      }
                    },
                  ),
                  const SizedBox(width: C.xs),
                  _testMenu(sec.servers, key: Key('dash-sub-test-${sec.id}')),
                  const SizedBox(width: C.xs),
                  if (s.onSubscriptionEdit != null) ...[
                    _subAction(
                      key: Key('dash-sub-edit-${sec.id}'),
                      icon: Icons.edit_outlined,
                      tip: 'Edit subscription',
                      onTap: () => s.onSubscriptionEdit?.call(context, sec.id),
                    ),
                    const SizedBox(width: C.xs),
                  ],
                  _subAction(
                    key: Key('dash-sub-delete-${sec.id}'),
                    icon: Icons.delete_outline,
                    tip: 'Delete subscription',
                    danger: true,
                    onTap: () {
                      final cb = s.onSubscriptionDelete;
                      if (cb != null) {
                        cb(context, sec.id);
                      } else if (!s.isLive) {
                        setState(() => _demoSubDeleted = true);
                      }
                    },
                  ),
                  const SizedBox(width: C.xs),
                ],
                AnimatedRotation(
                  turns: expanded ? 0.5 : 0,
                  duration: _feedbackDuration(context, spring: true),
                  curve: _settle,
                  child: Icon(Icons.expand_more,
                      size: 18, color: context.palette.textSecondary),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Merged list body: subscription sections (header + expanded
  /// server rows). Sections with no visible servers hide while
  /// searching/filtering; unfiltered they stay (with an empty caption
  /// when expanded) so subs never silently vanish.
  List<Widget> _sectionWidgets() {
    final sections = _sections();
    final filtering = _search.text.trim().isNotEmpty || _filter != 'all';
    final out = <Widget>[];
    Map<String, int>? rank;
    if (filtering && s is StitchLiveState) {
      final store = (s as StitchLiveState).store;
      final rows = store.applyServerView(
          store.servers.where((row) => !row.isInfoEntry).toList(),
          query: _search.text,
          filter: _filter);
      rank = {for (final row in rows.indexed) row.$2.id: row.$1};
    }
    for (final sec in sections) {
      final visible = sec.servers
          .where((row) => rank?.containsKey(row.id) ?? _serverVisible(row))
          .toList();
      if (rank != null) {
        visible.sort((a, b) => rank![a.id]!.compareTo(rank[b.id]!));
      } else if (_filter == 'fastest') {
        visible.sort((a, b) => a.ms.compareTo(b.ms));
      }
      if (filtering && visible.isEmpty) continue;
      if (out.isNotEmpty) out.add(const SizedBox(height: C.sm));
      final expanded = _sectionExpanded(sec, sections);
      out.add(_subHeader(sec, sections, expanded));
      out.add(TweenAnimationBuilder<double>(
        key: ValueKey(('subscription-body', sec.id)),
        tween: Tween(end: expanded ? 1.0 : 0.0),
        duration: motionDuration(context, const Duration(milliseconds: 255)),
        curve: Curves.easeOutCubic,
        builder: (_, height, child) => height == 0
            ? const SizedBox.shrink()
            : ClipRect(
                child: Align(
                  heightFactor: height,
                  alignment: Alignment.topCenter,
                  child: IgnorePointer(ignoring: !expanded, child: child),
                ),
              ),
        child: Builder(builder: (context) {
          return Column(children: [
            const SizedBox(height: C.sm),
            if (visible.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(
                    horizontal: C.md, vertical: C.sm),
                child: Text(
                    localized(context, 'No servers in this subscription yet'),
                    style: T.monoSm(color: context.palette.textSecondary)),
              ),
            for (final srv in visible)
              Padding(
                key: ValueKey((sec.id, srv.id.isEmpty ? srv.name : srv.id)),
                padding: const EdgeInsets.only(bottom: 6),
                child: _serverRow(srv),
              ),
          ]);
        }),
      ));
    }
    return out;
  }

  // ------------------------------------------------------------------- servers
  Widget _serversPanel() {
    final sections = _sectionWidgets();
    return _panelWithKey(
      'servers',
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const SectionHeading(Icons.dns_outlined, 'Servers'),
                const SizedBox(width: C.sm),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: C.sm, vertical: 2),
                  decoration: BoxDecoration(
                    color: context.palette.neutralChip,
                    borderRadius: BorderRadius.circular(C.rSm),
                    border: Border.all(color: context.palette.border),
                  ),
                  child: Text('${_servers.length}',
                      style: T.monoSm(color: context.palette.textPrimary)),
                ),
                const SizedBox(width: C.md),
                Expanded(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Flexible(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 320),
                          child: DarkTextField(
                            key: const Key('dash-search'),
                            controller: _search,
                            hint: tr(
                                context, 'Search servers...', 'جستجوی سرور…'),
                            search: true,
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                      ),
                      const SizedBox(width: C.sm),
                      _testMenu(_servers, key: const Key('dash-test-all')),
                      const SizedBox(width: C.sm),
                      HoverBuilder(
                        builder: (context, hovered) => GestureDetector(
                          key: const Key('dash-add-subscription'),
                          onTap: () => s.onAddSubscription?.call(context),
                          // Right-click menu (secondary tap can't steal
                          // the primary tap arena the way long-press can).
                          onSecondaryTapDown: (d) => s.onSubscriptionMenu
                              ?.call(context, d.globalPosition),
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: Tooltip(
                              message: 'Add subscription',
                              child: Container(
                                width: 36,
                                height: 36,
                                decoration: BoxDecoration(
                                  color: context.palette.surfacePressed
                                      .withValues(alpha: 0.85),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                      color: hovered
                                          ? context.palette.accent
                                              .withValues(alpha: 0.6)
                                          : context.palette.textPrimary
                                              .withValues(alpha: 0.15)),
                                ),
                                alignment: Alignment.center,
                                child: Icon(Icons.add,
                                    size: 15,
                                    color: hovered
                                        ? context.palette.textPrimary
                                        : context.palette.textSecondary),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: C.md),
            LayoutBuilder(
              builder: (context, constraints) => Row(
                children: [
                  for (final f in const [
                    ('all', 'All'),
                    ('healthy', 'Healthy'),
                    ('favorites', 'Favorites'),
                    ('fastest', 'Fastest')
                  ])
                    _filterTab(
                        tr(
                            context,
                            f.$2,
                            const {
                              'all': 'همه',
                              'healthy': 'سالم',
                              'favorites': 'محبوب',
                              'fastest': 'سریع‌ترین'
                            }[f.$1]!),
                        _filter == f.$1,
                        () => setState(() => _filter = f.$1),
                        compact: constraints.maxWidth <= 700),
                  const Spacer(),
                  if (s case StitchLiveState live)
                    ServerOrder(live.store,
                        compact: constraints.maxWidth <= 750, onSort: () {
                      if (_filter == 'fastest') setState(() => _filter = 'all');
                    }),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Divider(height: 1, color: context.palette.border),
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(C.rDefault),
                child: Scrollbar(
                  controller: _serverScroll,
                  child: SingleChildScrollView(
                    controller: _serverScroll,
                    padding: const EdgeInsets.all(C.sm),
                    child: Column(
                      children: [
                        if (sections.isEmpty || _servers.isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(C.md),
                            child: TextButton(
                                onPressed: () {
                                  if (_servers.isEmpty) {
                                    s.onAddSubscription?.call(context);
                                    return;
                                  }
                                  if (_search.text.isEmpty &&
                                      ['fastest', 'healthy']
                                          .contains(_filter)) {
                                    s.onDelayTest?.call(
                                        _servers.map((s) => s.id).toList());
                                    return;
                                  }
                                  setState(() {
                                    _search.clear();
                                    _filter = 'all';
                                  });
                                },
                                child: Text(_servers.isEmpty
                                    ? tr(
                                        context,
                                        'No servers yet — add a subscription to get started',
                                        'افزودن اشتراک برای شروع')
                                    : _search.text.isNotEmpty
                                        ? tr(
                                            context,
                                            'No results · Clear search',
                                            'بدون نتیجه · پاک کردن جستجو')
                                        : _filter == 'favorites'
                                            ? tr(
                                                context,
                                                'No favorites · Show all',
                                                'بدون علاقه‌مندی · نمایش همه')
                                            : _filter == 'healthy'
                                                ? tr(
                                                    context,
                                                    'No healthy servers · Test delay',
                                                    'سرور سالمی یافت نشد · آزمایش تأخیر')
                                                : tr(
                                                    context,
                                                    'No measured servers · Test delay',
                                                    'سروری آزمایش نشده · آزمایش تأخیر'))),
                          ),
                        ...sections,
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _filterTab(String label, bool active, VoidCallback onTap,
      {bool compact = false}) {
    return HoverBuilder(
      builder: (context, hovered) => GestureDetector(
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: _feedbackDuration(context),
            curve: C.easeStateChange,
            padding: EdgeInsets.symmetric(
                horizontal: compact ? C.sm : C.md, vertical: C.xs),
            decoration: BoxDecoration(
                color: active
                    ? context.palette.accentTint
                    : hovered
                        ? context.palette.surfaceHover
                        : null,
                borderRadius: BorderRadius.circular(7)),
            child: AnimatedScale(
                scale: active
                    ? 1.04
                    : hovered
                        ? 1.02
                        : 1,
                duration: _feedbackDuration(context, spring: true),
                curve: _settle,
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: T.labelLg(
                        color: active
                            ? context.palette.accent
                            : (hovered
                                ? context.palette.textPrimary
                                : context.palette.textSecondary)))),
          ),
        ),
      ),
    );
  }

  Widget _serverRow(_Server srv) {
    // Live: the ACTIVE highlight + Connected chip must reflect an
    // actual tunnel, not merely the pinned selection (a failed
    // connect previously left the row claiming "Connected").
    final isActive = srv.id.isNotEmpty
        ? srv.id == s.activeServerId
        : srv.name == s.activeNode;
    final selected = isActive && !srv.offline && (s.isConnected || !s.isLive);
    return HoverBuilder(
      builder: (context, hovered) {
        return GestureDetector(
          onTap: srv.offline
              ? null
              : () => _switchToNode(srv.name, srv.msText, srv.flag, id: srv.id),
          onSecondaryTapDown: srv.id.isEmpty
              ? null
              : (d) => s.onServerMenu?.call(context, d.globalPosition, srv.id),
          child: MouseRegion(
            cursor: srv.offline
                ? SystemMouseCursors.basic
                : SystemMouseCursors.click,
            child: AnimatedOpacity(
              duration: _feedbackDuration(context),
              opacity: srv.offline && !hovered ? 0.75 : 1,
              child: AnimatedContainer(
                duration: _feedbackDuration(context),
                curve: C.easeStateChange,
                padding: EdgeInsets.symmetric(
                    horizontal: C.md,
                    vertical: switch (s) {
                      StitchLiveState live =>
                        live.store.insights.serverPadding(C.sm),
                      _ => C.sm,
                    }),
                decoration: BoxDecoration(
                  color: selected
                      ? context.palette.accentTint
                      : (hovered && !srv.offline
                          ? context.palette.surfaceHover.withValues(alpha: 0.75)
                          : Colors.transparent),
                  borderRadius: BorderRadius.circular(C.rDefault),
                  border: Border.all(
                      color: selected
                          ? context.palette.accentBorder
                          : Colors.transparent),
                ),
                child: Row(
                  children: [
                    GestureDetector(
                      onTap: () {
                        if (srv.id.isNotEmpty && s.onToggleFavorite != null) {
                          s.onToggleFavorite!(srv.id);
                        } else {
                          setState(() => srv.fav = !srv.fav);
                        }
                      },
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: AnimatedScale(
                              scale: srv.fav ? 1.14 : 1,
                              duration:
                                  _feedbackDuration(context, spring: true),
                              curve: _settle,
                              child: Tooltip(
                                  message: srv.fav
                                      ? tr(context, 'Remove favorite',
                                          'حذف از علاقه‌مندی‌ها')
                                      : tr(context, 'Add favorite',
                                          'افزودن به علاقه‌مندی‌ها'),
                                  child: Icon(
                                    srv.fav ? Icons.star : Icons.star_outline,
                                    size: 15,
                                    color: srv.fav
                                        ? context.palette.accent
                                        : context.palette.textSecondary,
                                  ))),
                        ),
                      ),
                    ),
                    const SizedBox(width: C.md),
                    AnimatedScale(
                        scale: hovered && !srv.offline ? 1.10 : 1,
                        duration: _feedbackDuration(context, spring: true),
                        curve: _settle,
                        child: FlagView(code: srv.flag, width: 20)),
                    const SizedBox(width: C.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(srv.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: T.titleMd(
                                        color: context.palette.textPrimary)),
                              ),
                              if (selected) ...[
                                const SizedBox(width: C.sm),
                                Text(localized(context, 'ACTIVE'),
                                    style: T.monoSm(
                                        color: context.palette.success)),
                              ],
                            ],
                          ),
                          if (s.isTestingServer(srv.id))
                            Text(
                                s.testingDownload
                                    ? tr(context, 'Downloading…',
                                        'در حال دانلود…')
                                    : tr(context, 'Testing delay…',
                                        'آزمایش تأخیر…'),
                                style: T.monoSm(color: context.palette.accent))
                          else if (srv.downloadLabel.isNotEmpty)
                            Text(srv.downloadLabel,
                                style: T.monoSm(
                                    color: context.palette.textPrimary)),
                          Text(
                              '${srv.protocol}${srv.score == null ? '' : ' · ${srv.score}/100'}',
                              style: T.monoSm(
                                  color: context.palette.textSecondary)),
                        ],
                      ),
                    ),
                    _serverRight(srv, selected),
                    if (s.isLive) _testMenu([srv], compact: true),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _serverRight(_Server srv, bool selected) {
    if (srv.offline) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('---', style: T.monoMd(color: context.palette.danger)),
          const SizedBox(width: C.md),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: 2),
            decoration: BoxDecoration(
              color: context.palette.danger.withValues(alpha: 0.40),
              borderRadius: BorderRadius.circular(C.rSm),
              border: Border.all(
                  color: context.palette.danger.withValues(alpha: 0.40)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                        color: context.palette.danger, shape: BoxShape.circle)),
                const SizedBox(width: C.xs),
                Text(localized(context, 'Offline'),
                    style: T.monoSm(color: context.palette.danger)),
              ],
            ),
          ),
        ],
      );
    }
    if (selected) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FlipStat(srv.msText, style: T.monoMd(color: context.palette.success)),
          const SizedBox(width: C.md),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: 2),
            decoration: BoxDecoration(
              color: context.palette.success.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(C.rDefault),
              border: Border.all(
                  color: context.palette.success.withValues(alpha: 0.40)),
            ),
            child: Text(localized(context, 'Connected'),
                style: T.monoSm(color: context.palette.success)),
          ),
        ],
      );
    }
    final msColor = switch (srv.health) {
      'degraded' => Colors.amber,
      'healthy' => context.palette.success,
      _ => context.palette.textSecondary
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (s.isTestingServer(srv.id))
          const SizedBox.square(
              dimension: 14, child: CircularProgressIndicator(strokeWidth: 2))
        else
          Tooltip(
              message: localized(context, srv.health),
              child: FlipStat(
                  srv.health == 'unknown'
                      ? tr(context, 'Untested', 'آزمایش نشده')
                      : srv.msText,
                  style: T.monoMd(color: msColor))),
        const SizedBox(width: C.md),
        HoverBuilder(
          builder: (context, hovered) => GestureDetector(
            onTap: () =>
                _switchToNode(srv.name, srv.msText, srv.flag, id: srv.id),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: C.md, vertical: C.xs),
                decoration: BoxDecoration(
                  color: context.palette.surfacePressed.withValues(alpha: 0.90),
                  borderRadius: BorderRadius.circular(C.rDefault),
                  border: Border.all(
                      color: hovered
                          ? context.palette.accent
                          : context.palette.textPrimary
                              .withValues(alpha: 0.15)),
                ),
                child: Text(localized(context, 'Switch'),
                    style: T.labelSm(
                        color: hovered
                            ? context.palette.accent
                            : context.palette.textPrimary)),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Icon that spins at spinSlow 0.8s linear while [spinning]
/// (animate-spin-fast in the HTML).
class _SpinningIcon extends StatefulWidget {
  final IconData icon;
  final bool spinning;
  final double size;
  final Color color;
  const _SpinningIcon(
      {required this.icon,
      required this.spinning,
      required this.size,
      required this.color});

  @override
  State<_SpinningIcon> createState() => _SpinningIconState();
}

class _SpinningIconState extends State<_SpinningIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 800));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSpin();
  }

  @override
  void didUpdateWidget(_SpinningIcon old) {
    super.didUpdateWidget(old);
    _syncSpin();
  }

  void _syncSpin() {
    final spin = !MediaQuery.disableAnimationsOf(context) && widget.spinning;
    if (spin && !_c.isAnimating) {
      _c.repeat();
    } else if (!spin && _c.isAnimating) {
      _c.stop();
      _c.value = 0;
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.spinning) {
      return Icon(widget.icon, size: widget.size, color: widget.color);
    }
    return RotationTransition(
      turns: _c,
      child: Icon(widget.icon, size: widget.size, color: widget.color),
    );
  }
}
