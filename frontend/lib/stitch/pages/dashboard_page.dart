import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n_ext.dart';
import '../state.dart';
import '../theme.dart';
import '../widgets/bento.dart';
import '../widgets/common.dart';
import '../widgets/flags.dart';
import '../widgets/roaming_robot.dart';
import '../widgets/robot.dart';
import '../widgets/traffic_chart.dart';

class _Server {
  final String name;
  final int ms;
  final String flag;
  final bool offline;
  bool fav;

  /// Live wiring: daemon server id ('' in demo) + protocol line.
  final String id;
  final String protocol;

  /// Owning subscription id for the merged panel's sections (''
  /// = manual/demo bucket).
  final String subscriptionId;
  _Server(this.name, this.ms, this.flag,
      {required this.offline,
      required this.fav,
      this.id = '',
      this.protocol = 'VLESS / REALITY',
      this.subscriptionId = ''});
  String get msText => offline || ms < 0 ? '---' : '$ms ms';
}

class _QuickNode {
  final String name;
  final String ms;
  final String flag;
  final String id;
  final String protocol;
  const _QuickNode(this.name, this.ms, this.flag,
      {this.id = '', this.protocol = 'VLESS / REALITY'});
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

const _quickNodes = [
  _QuickNode('Turkey-1', '23 ms', 'tr'),
  _QuickNode('Turkey-2', '23 ms', 'tr'),
  _QuickNode('Germany-5', '24 ms', 'de'),
  _QuickNode('Germany-6', '25 ms', 'de'),
];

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
  final GlobalKey<VpnRobotState> _robotKey = GlobalKey();
  final GlobalKey<RoamingRobotOverlayState> _roamingKey = GlobalKey();
  final GlobalKey _dialKey = GlobalKey();
  final Map<String, GlobalKey> _panelKeys = {
    'connection': GlobalKey(),
    'traffic': GlobalKey(),
    'subscription': GlobalKey(),
    'servers': GlobalKey(),
  };

  late final BentoController _bento = BentoController([
    BentoItemState(
        id: 'connection',
        title: 'Connection',
        defaultSpan: 5,
        defaultHeight: 310),
    BentoItemState(
        id: 'traffic',
        title: 'Live Traffic',
        defaultSpan: 7,
        defaultHeight: 384),
    BentoItemState(
        id: 'subscription',
        title: 'Subscription',
        defaultSpan: 5,
        defaultHeight: 392),
    BentoItemState(
        id: 'servers', title: 'Servers', defaultSpan: 7, defaultHeight: 432),
  ]);

  // live traffic stats (initial HTML values)
  String _statDown = '65.5 KB/s';
  String _statUp = '633.4 KB/s';
  Timer? _trafficTimer;
  final math.Random _rng = math.Random();

  // Ping All micro-state
  String _pingLabel = 'Ping All';
  IconData _pingIcon = Icons.speed_outlined;
  bool _pingSpinning = false;
  bool _pingDisabled = false;
  Timer? _pingTimer1;
  Timer? _pingTimer2;

  // Sync subscription spin (650ms)
  bool _syncSpinning = false;
  Timer? _syncTimer;

  // connection toggle (480ms 'connecting')
  bool _toggling = false;
  // HTML initial hint is 'Connected — click to disconnect' (static DOM);
  // the JS renderConnectionState() rewrite to 'click button to ...'
  // only happens after the first toggle / node switch.
  bool _hintButtonWord = false;
  Timer? _toggleTimer;
  String? _connectingHint;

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
            fav: r.fav,
            id: r.id,
            protocol: r.protocolLine,
            subscriptionId: r.subscriptionId),
    ];
  }

  /// Quick-switch nodes: fastest healthy live servers (untested last,
  /// shown as '---'), demo list otherwise.
  List<_QuickNode> get _quickNodesNow {
    final live = s.liveServers;
    if (live == null) return _quickNodes;
    final usable = live.where((r) => !r.offline).toList()
      ..sort((a, b) {
        final am = a.ms < 0 ? 1 << 30 : a.ms;
        final bm = b.ms < 0 ? 1 << 30 : b.ms;
        return am.compareTo(bm);
      });
    return [
      for (final r in usable.take(4))
        _QuickNode(r.name, r.msText, r.flag,
            id: r.id, protocol: r.protocolLine),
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
  bool _dialHovered = false;
  bool _dialPressed = false;

  ConnectiveState get s => widget.state;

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
    _pingTimer1?.cancel();
    _pingTimer2?.cancel();
    _syncTimer?.cancel();
    _toggleTimer?.cancel();
    _serverScroll.dispose();
    _search.dispose();
    _pointer.dispose();
    super.dispose();
  }

  void _toggleConnection() {
    if (_toggling) return;
    // Live: the store owns the state machine; the robot press is the
    // only local feedback (connecting chrome comes from robotMode).
    if (s.onToggleConnection != null) {
      _robotKey.currentState?.press();
      _hintButtonWord = true;
      s.onToggleConnection!();
      return;
    }
    _toggling = true;
    _robotKey.currentState?.press();
    setState(() {
      s.robotMode = RobotMode.connecting;
      _connectingHint = s.isConnected ? 'Disconnecting...' : 'Connecting...';
    });
    s.poke();
    _toggleTimer = Timer(const Duration(milliseconds: 480), () {
      if (!mounted) return;
      _toggling = false;
      final next = !s.isConnected;
      setState(() {
        _connectingHint = null;
        if (!next) {
          _statDown = '0.0 KB/s';
          _statUp = '0.0 KB/s';
        }
      });
      _hintButtonWord = true;
      s.isConnected = next;
      s.robotMode = next ? RobotMode.connected : RobotMode.disconnected;
      s.poke();
    });
  }

  void _switchToNode(String name, String ms, String flag, {String id = ''}) {
    _hintButtonWord = true;
    if (id.isNotEmpty && s.onServerConnect != null) {
      s.onServerConnect!(id);
      return;
    }
    s.switchToNode(name, ms, flag);
    setState(() {});
  }

  String get _modeHelperText {
    return 'Manual — ${s.activeNode} pinned';
  }

  String get _orbHintText {
    if (s.isLive) {
      if (s.toggling) {
        return s.busyDisconnecting ? 'Disconnecting...' : 'Connecting...';
      }
      return s.isConnected
          ? 'Connected — click button to disconnect'
          : 'Disconnected — click button to connect';
    }
    if (_connectingHint != null) return _connectingHint!;
    if (!_hintButtonWord) return 'Connected — click to disconnect';
    return s.isConnected
        ? 'Connected — click button to disconnect'
        : 'Disconnected — click button to connect';
  }

  Color get _orbHintColor {
    if (_connectingHint != null) {
      // JS only changes text during connecting; class from last render stays.
      return s.isConnected ? C.tertiary : C.onSurfaceVariant;
    }
    return s.isConnected ? C.tertiary : C.onSurfaceVariant;
  }

  void _pingAll() {
    if (_pingDisabled) return;
    final livePing = s.onPingAll;
    setState(() {
      _pingDisabled = true;
      _pingLabel = 'Testing ${_servers.length}...';
      _pingIcon = Icons.sync;
      _pingSpinning = true;
    });
    if (livePing != null) {
      livePing().then((_) {
        if (!mounted) return;
        // Completion of the *request* is not updated results (they
        // stream in via health events): no fake "Updated" ✓ flash.
        setState(() {
          _pingSpinning = false;
          _pingIcon = Icons.speed_outlined;
          _pingLabel = 'Ping All';
          _pingDisabled = false;
        });
      });
      return;
    }
    _pingTimer1 = Timer(const Duration(milliseconds: 700), () {
      if (!mounted) return;
      setState(() {
        _pingSpinning = false;
        _pingIcon = Icons.check;
        _pingLabel = 'Updated';
      });
      _pingTimer2 = Timer(const Duration(milliseconds: 900), () {
        if (!mounted) return;
        setState(() {
          _pingIcon = Icons.speed_outlined;
          _pingLabel = 'Ping All';
          _pingDisabled = false;
        });
      });
    });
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
          detail: s.liveSubscription?.detail ??
              '18 servers · Expires Jan 9, 2027',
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
        name: 'Manual servers',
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
      final set = {...(_expandedSubs ?? {_defaultExpandedId(sections)})};
      if (!set.remove(sec.id)) set.add(sec.id);
      _expandedSubs = set;
    });
  }

  bool _serverVisible(_Server srv) {
    var matchesFilter = true;
    if (_filter == 'healthy') matchesFilter = !srv.offline;
    if (_filter == 'favorites') matchesFilter = srv.fav;
    if (_filter == 'fastest') {
      matchesFilter = !srv.offline && srv.ms >= 0 && srv.ms <= 30;
    }
    final q = _search.text.trim().toLowerCase();
    final matchesSearch = q.isEmpty || srv.name.toLowerCase().contains(q);
    return matchesFilter && matchesSearch;
  }

  @override
  Widget build(BuildContext context) {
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
                  child: ConstrainedBox(
                    // Outer div is min-h-[1024px]: page height locks at
                    // 1024 (header ~57 + padding 32 + grid 935); it does
                    // not grow with the viewport beyond that.
                    constraints:
                        const BoxConstraints(minHeight: 1024 - 57 - 32),
                    child: Padding(
                      padding: const EdgeInsets.all(C.lg),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _notices(),
                          BentoGrid(
                            controller: _bento,
                            builders: {
                              'connection': (_) => _connectionPanel(),
                              'traffic': (_) => _trafficPanel(),
                              'subscription': (_) => _subscriptionPanel(),
                              'servers': (_) => _serversPanel(),
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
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
    void add(Widget w) {
      if (out.isNotEmpty) out.add(const SizedBox(height: C.md));
      out.add(w);
    }

    // lastError itself is rendered by the shared shell banner
    // (bug47) on every tab — not duplicated here.
    if (!s.backendAlive) {
      add(_notice(
        icon: Icons.cloud_off_outlined,
        color: C.primary,
        message: 'Backend unavailable — showing last known state.',
        actionLabel: 'Retry',
        onAction: s.onReconnect,
      ));
    }
    if (s.foreignTunText.isNotEmpty) {
      add(_notice(
        icon: Icons.warning_amber,
        color: C.primary,
        message:
            'Another VPN tunnel (${s.foreignTunText}) is active. Connecting may conflict — the backend will fail safely rather than corrupt routes.',
      ));
    }
    if (s.routingPendingReconnect) {
      add(_notice(
        icon: Icons.settings_backup_restore,
        color: C.primary,
        message:
            'Routing changes are saved but not active yet — reconnect to apply them.',
        actionLabel: 'Reconnect',
        actionKey: const Key('routing-reconnect-button'),
        onAction: s.onReconnectToApply,
      ));
    }
    if (out.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: C.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: out,
      ),
    );
  }

  Widget _notice({
    required IconData icon,
    required Color color,
    required String message,
    String? actionLabel,
    Key? actionKey,
    VoidCallback? onAction,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: C.sm),
      decoration: BoxDecoration(
        color: C.surfaceContainer.withValues(alpha: 0.85),
        borderRadius: BorderRadius.circular(C.rDefault),
        border: Border.all(color: color.withValues(alpha: 0.40)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: C.sm),
          Expanded(child: Text(message, style: T.bodySm(color: C.onSurface))),
          if (actionLabel != null) ...[
            const SizedBox(width: C.sm),
            GestureDetector(
              key: actionKey,
              onTap: onAction,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Text(actionLabel, style: T.labelLg(color: C.primary)),
              ),
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _headerActions() {
    final actions = <Widget>[];
    // hidden boxes bar (renderHiddenBar chips)
    for (final b in _bento.hiddenItems) {
      actions.add(
        GestureDetector(
          onTap: () => _bento.restoreBox(b),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: C.sm, vertical: C.xs),
              decoration: BoxDecoration(
                color: C.surfaceContainerHigh.withValues(alpha: 0.9),
                borderRadius: BorderRadius.circular(9999),
                border: Border.all(color: C.primary.withValues(alpha: 0.40)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.visibility_outlined,
                      size: 13, color: C.primary),
                  const SizedBox(width: 4),
                  Text(b.title, style: T.labelSm(color: C.primary)),
                ],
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
          iconColor: C.onSurfaceVariant,
          iconSize: 15,
          onPressed: () {
            _bento.resetLayout();
            _bento.clearSaved();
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
                        ? C.primaryContainer
                        : C.surfaceContainer.withValues(alpha: 0.75),
                    borderRadius: BorderRadius.circular(9999),
                    border: Border.all(
                        color: active
                            ? C.primary.withValues(alpha: 0.60)
                            : (hovered
                                ? C.primary.withValues(alpha: 0.6)
                                : C.onSurfaceA(0.15))),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                          active
                              ? Icons.check
                              : Icons.dashboard_customize_outlined,
                          size: 15,
                          color: active ? C.onPrimaryContainer : C.primary),
                      const SizedBox(width: C.xs),
                      Text(active ? 'Done' : 'Customize',
                          style: T.labelLg(
                              color: active
                                  ? C.onPrimaryContainer
                                  : C.onSurfaceVariant)),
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
    return _panelWithKey(
      'connection',
      Panel(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _dial(),
                const SizedBox(width: C.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          FlagView(code: s.activeFlag, width: 24),
                          const SizedBox(width: C.sm),
                          Expanded(
                              child: Text(s.activeNode,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: T.headlineLg(color: C.onSurface))),
                          _latencyChip(),
                        ],
                      ),
                      const SizedBox(height: C.sm),
                      Text(
                          s.isLive
                              ? s.activeProtocolLine
                              : 'VLESS / REALITY · EU-West',
                          style: T.monoMd(color: C.onSurfaceVariant)),
                      const SizedBox(height: C.sm),
                      Text(_orbHintText, style: T.bodySm(color: _orbHintColor)),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: C.md),
            Container(height: 1, color: C.onSurfaceA(0.10)),
            const SizedBox(height: C.md),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Server selection',
                          style: T.titleMd(color: C.onSurface)),
                      Text(_modeHelperText,
                          style: T.bodySm(color: C.onSurfaceVariant)),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _latencyChip() {
    return HoverBuilder(
      builder: (context, hovered) {
        return Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: C.md, vertical: C.xs),
              decoration: BoxDecoration(
                color: C.surfaceContainer.withValues(alpha: 0.80),
                borderRadius: BorderRadius.circular(C.rSm),
                border: Border.all(color: C.onSurfaceA(0.10)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                        color: s.isConnected ? C.tertiary : C.outline,
                        shape: BoxShape.circle),
                  ),
                  const SizedBox(width: C.xs),
                  Text(s.activeMs,
                      style: T.monoMd(
                          color:
                              s.isConnected ? C.tertiary : C.onSurfaceVariant)),
                ],
              ),
            ),
            if (hovered)
              Positioned(
                right: 0,
                top: 34,
                child: Container(
                  width: 192,
                  padding: const EdgeInsets.all(C.sm),
                  decoration: BoxDecoration(
                    color: C.surfaceContainerHighest.withValues(alpha: 0.95),
                    borderRadius: BorderRadius.circular(C.rDefault),
                    border: Border.all(color: C.onSurfaceA(0.15)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('Latency Breakdown',
                          style: T.labelSm(color: C.onSurface)),
                      const SizedBox(height: 2),
                      Text(
                          s.isLive
                              ? s.latencyBreakdownText
                              : 'TCP: 42 ms · TLS: 55 ms',
                          style: T.monoSm(color: C.onSurfaceVariant)),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _dial() {
    final mode = s.robotMode;
    Color borderColor;
    List<BoxShadow> shadows;
    Color glow;
    switch (mode) {
      case RobotMode.connected:
        borderColor = _dialHovered
            ? C.tertiary.withValues(alpha: 0.75)
            : C.tertiary.withValues(alpha: 0.40);
        glow = const Color(0xFF44FF9C);
        shadows = [
          const BoxShadow(
              color: Color(0xD1000000), blurRadius: 32, offset: Offset(0, 16)),
          BoxShadow(color: C.tertiary.withValues(alpha: 0.18), blurRadius: 28),
        ];
      case RobotMode.connecting:
        borderColor = C.primary.withValues(alpha: 0.50);
        glow = const Color(0xFFFFB52E);
        shadows = [
          const BoxShadow(
              color: Color(0xD1000000), blurRadius: 32, offset: Offset(0, 16)),
          BoxShadow(
              color: C.primaryContainer.withValues(alpha: 0.22),
              blurRadius: 28),
        ];
      case RobotMode.disconnected:
        borderColor = _dialHovered
            ? C.primary.withValues(alpha: 0.70)
            : C.error.withValues(alpha: 0.45);
        glow = const Color(0xFFFF4552);
        shadows = [
          const BoxShadow(
              color: Color(0xD1000000), blurRadius: 32, offset: Offset(0, 16)),
          BoxShadow(
              color: const Color(0xFFEF4444).withValues(alpha: 0.15),
              blurRadius: 24),
        ];
    }
    if (_dialPressed) {
      shadows = const [
        BoxShadow(
            color: Color(0xD9000000), blurRadius: 12, offset: Offset(0, 4))
      ];
    }
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _dialHovered = true),
      onExit: (_) => setState(() => _dialHovered = false),
      child: Focus(
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.enter ||
                  event.logicalKey == LogicalKeyboardKey.space)) {
            _toggleConnection();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: GestureDetector(
          key: const Key('connect-button'),
          onTap: _toggleConnection,
          onTapDown: (_) => setState(() => _dialPressed = true),
          onTapUp: (_) => setState(() => _dialPressed = false),
          onTapCancel: () => setState(() => _dialPressed = false),
          onLongPress: () => _roamingKey.currentState?.triggerEscape(),
          child: AnimatedScale(
            scale: _dialPressed ? 0.97 : (_dialHovered ? 1.02 : 1),
            duration: C.stateChange,
            curve: C.easeStateChange,
            child: Padding(
              padding: EdgeInsets.only(top: _dialPressed ? 1 : 0),
              child: AnimatedContainer(
                key: _dialKey,
                duration: C.stateChange,
                curve: C.easeStateChange,
                width: 160,
                height: 160,
                padding: const EdgeInsets.all(C.sm),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      C.surfaceContainerHigh,
                      C.surfaceContainerLow,
                      C.surfaceDim
                    ],
                  ),
                  shape: BoxShape.circle,
                  border: Border.all(color: borderColor),
                  boxShadow: shadows,
                ),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: const RadialGradient(
                          center: Alignment(0, -0.48),
                          radius: 1.1,
                          colors: [
                            Color(0xFF22252D),
                            Color(0xFF111318),
                            Color(0xFF08090C)
                          ],
                          stops: [0, 0.7, 1],
                        ),
                        border: Border.all(color: C.onSurfaceA(0.10)),
                      ),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          CustomPaint(painter: DialRingPainter(glow)),
                          // inset top shadow of the well (approx of inset_0_6px_18px)
                          const DecoratedBox(
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.center,
                                colors: [Color(0xE0000000), Color(0x00000000)],
                              ),
                            ),
                          ),
                          Center(
                            child: Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: VpnRobot(
                                key: _robotKey,
                                mode: mode,
                                pointerGlobal: _pointer,
                                bentoEvents: s.bentoEvent,
                                sweatVisible: _sweat,
                                opacity: _dialHidden ? 0 : 1,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (_dialBubble != null)
                      Positioned(
                        top: -12,
                        left: 0,
                        right: 0,
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 2),
                            decoration: BoxDecoration(
                              color: C.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(9999),
                              border: Border.all(
                                  color: C.primary.withValues(alpha: 0.40)),
                              boxShadow: const [
                                BoxShadow(
                                    color: Color(0x66000000),
                                    blurRadius: 8,
                                    offset: Offset(0, 4))
                              ],
                            ),
                            child: Text(_dialBubble!,
                                style: T.monoSm(color: C.onSurface)),
                          ),
                        ),
                      ),
                    Positioned(
                      bottom: -4,
                      right: -8,
                      child: IgnorePointer(
                          child:
                              DialToolbox(open: _toolboxOpen, lidDeg: _lidDeg)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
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
            Row(
              children: [
                Text('Live Traffic', style: T.headlineMd(color: C.onSurface)),
                const SizedBox(width: C.sm),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: C.sm, vertical: 2),
                  decoration: BoxDecoration(
                    color: s.isConnected
                        ? C.tertiaryContainer.withValues(alpha: 0.20)
                        : C.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(C.rSm),
                    border: Border.all(
                        color: s.isConnected
                            ? C.tertiary.withValues(alpha: 0.30)
                            : C.outlineVariant),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                            color: s.isConnected ? C.tertiary : C.outline,
                            shape: BoxShape.circle),
                      ),
                      const SizedBox(width: C.xs),
                      Text(s.isConnected ? 'Live' : 'Paused',
                          style: T.monoSm(
                              color: s.isConnected
                                  ? C.tertiary
                                  : C.onSurfaceVariant)),
                    ],
                  ),
                ),
                const Spacer(),
                _legendDot(C.tertiary, 'Upload'),
                const SizedBox(width: C.lg),
                _legendDot(C.secondary, 'Download'),
              ],
            ),
            const SizedBox(height: C.md),
            _statCards(),
            const SizedBox(height: C.md),
            _chartBox(),
          ],
        ),
      ),
    );
  }

  Widget _legendDot(Color c, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
        const SizedBox(width: C.xs),
        Text(label, style: T.bodySm(color: C.onSurfaceVariant)),
      ],
    );
  }

  Widget _statCard(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: C.sm),
      decoration: BoxDecoration(
        color: C.surfaceDim.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(C.rDefault),
        border: Border.all(color: C.onSurfaceA(0.10)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(label, style: T.labelSm(color: C.onSurfaceVariant)),
          Text(value,
              style: T.headlineMd(color: color),
              overflow: TextOverflow.ellipsis),
        ],
      ),
    );
  }

  Widget _statCards() {
    final cards = [
      _statCard('Downlink', _downText, C.secondary),
      _statCard('Uplink', _upText, C.tertiary),
      _statCard('Session', s.isLive ? s.sessionText : '1.82 GB', C.onSurface),
      _statCard('Uptime', s.isLive ? s.uptimeText : '1h 09m', C.onSurface),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final perRow = ((constraints.maxWidth + C.sm) ~/ 120).clamp(1, 4);
        final rows = <Widget>[];
        for (var i = 0; i < cards.length; i += perRow) {
          final slice = cards.sublist(i, math.min(i + perRow, cards.length));
          rows.add(Row(
            children: [
              for (var j = 0; j < slice.length; j++) ...[
                if (j > 0) const SizedBox(width: C.sm),
                Expanded(child: slice[j]),
              ],
            ],
          ));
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

  Widget _chartBox() {
    return Container(
      height: 176,
      padding:
          const EdgeInsets.only(left: C.md, right: C.md, top: C.sm, bottom: 4),
      decoration: BoxDecoration(
        color: C.surfaceDim.withValues(alpha: 0.70),
        borderRadius: BorderRadius.circular(C.rDefault),
        border: Border.all(color: C.onSurfaceA(0.10)),
      ),
      child: Column(
        children: [
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(s.isLive ? s.chartAxisTopText : '5.0 MB/s',
                        style: T.monoSm(color: C.onSurfaceVariant)),
                    Text(s.isLive ? s.chartAxisMidText : '2.5 MB/s',
                        style: T.monoSm(color: C.onSurfaceVariant)),
                    Text('0 B/s', style: T.monoSm(color: C.onSurfaceVariant)),
                  ],
                ),
                const SizedBox(width: C.sm),
                Expanded(
                    child: TrafficChart(
                        connected: s.isConnected,
                        upValues: s.chartUpValues,
                        downValues: s.chartDownValues)),
              ],
            ),
          ),
          Container(height: 1, color: C.onSurfaceA(0.10)),
          Padding(
            padding: const EdgeInsets.only(left: 64, top: 4),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (final t in (s.chartTimeLabels.isNotEmpty
                    ? s.chartTimeLabels
                    : const ['13:19:44', '13:20:04', '13:20:23', '13:20:43']))
                  Text(t, style: T.monoSm(color: C.onSurfaceVariant)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------- subscription
  // Quick Switch only now: subscription management (collapsible
  // sections with per-sub Update/Test/Delete) lives in the merged
  // Servers panel; this cell keeps the one-click fastest servers.
  Widget _subscriptionPanel() {
    return _panelWithKey(
      'subscription',
      Panel(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text('Quick Switch · Fastest',
                          style: T.titleMd(color: C.onSurface)),
                    ),
                    const SizedBox(width: C.sm),
                    Flexible(
                      child: Text('One-click connect',
                          style: T.bodySm(color: C.onSurfaceVariant),
                          textAlign: TextAlign.end),
                    ),
                  ],
                ),
                const SizedBox(height: C.sm),
                _quickGrid(),
              ],
            ),
            Text(
                'Subscriptions live in the Servers panel — expand one to see its servers.',
                style: T.bodySm(color: C.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }

  Widget _quickGrid() {
    final nodes = _quickNodesNow;
    return LayoutBuilder(
      builder: (context, constraints) {
        final perRow = ((constraints.maxWidth + C.sm) ~/ 158).clamp(1, 4);
        final rows = <Widget>[];
        for (var i = 0; i < nodes.length; i += perRow) {
          final slice = nodes.sublist(i, math.min(i + perRow, nodes.length));
          rows.add(Row(
            children: [
              for (final q in slice) ...[
                Expanded(child: _quickCard(q)),
                if (q != slice.last) const SizedBox(width: C.sm),
              ],
            ],
          ));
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

  Widget _quickCard(_QuickNode q) {
    // Identity by id when rows carry ids (live); name fallback only
    // for demo rows (id '').
    final selected = q.id.isNotEmpty
        ? q.id == s.activeServerId
        : s.activeNode == q.name;
    return HoverBuilder(
      builder: (context, hovered) {
        return GestureDetector(
          onTap: () => _switchToNode(q.name, q.ms, q.flag, id: q.id),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: AnimatedContainer(
              duration: C.stateChange,
              curve: C.easeStateChange,
              padding: const EdgeInsets.all(C.md),
              decoration: BoxDecoration(
                color: selected
                    ? C.surfaceContainerHigh.withValues(alpha: 0.95)
                    : C.surfaceContainer
                        .withValues(alpha: hovered ? 0.85 : 0.75),
                borderRadius: BorderRadius.circular(C.rDefault),
                border: Border.all(
                    color: selected
                        ? C.tertiary.withValues(alpha: 0.50)
                        : (hovered
                            ? C.primary.withValues(alpha: 0.6)
                            : C.onSurfaceA(0.10))),
                boxShadow: selected
                    ? const [
                        BoxShadow(
                            color: Color(0xB3000000),
                            blurRadius: 24,
                            offset: Offset(0, 10),
                            spreadRadius: -4),
                      ]
                    : const [
                        BoxShadow(
                            color: Color(0x8C000000),
                            blurRadius: 16,
                            offset: Offset(0, 6),
                            spreadRadius: -6)
                      ],
                // border-t lighter (approx via top highlight handled by panel order)
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      FlagView(code: q.flag, width: 20),
                      const SizedBox(width: C.sm),
                      Expanded(
                          child: Text(q.name,
                              style: T.titleMd(color: C.onSurface),
                              overflow: TextOverflow.ellipsis)),
                      Text(q.ms, style: T.monoSm(color: C.tertiary)),
                    ],
                  ),
                  const SizedBox(height: C.xs),
                  Text(q.protocol, style: T.monoSm(color: C.onSurfaceVariant)),
                ],
              ),
            ),
          ),
        );
      },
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
            message: tip,
            child: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: C.surfaceContainerHigh.withValues(alpha: 0.85),
                shape: BoxShape.circle,
                border: Border.all(
                  color: hovered
                      ? (danger ? C.error.withValues(alpha: 0.6) : C.primary.withValues(alpha: 0.6))
                      : C.onSurfaceA(0.15),
                ),
              ),
              alignment: Alignment.center,
              child: _SpinningIcon(
                  icon: icon,
                  spinning: spinning,
                  size: 13,
                  color: hovered
                      ? (danger ? C.error : C.onSurface)
                      : C.onSurfaceVariant),
            ),
          ),
        ),
      ),
    );
  }

  /// Collapsible subscription header for the merged Servers panel:
  /// tap anywhere toggles expansion; Update / Test all / Delete sit
  /// beside the name and never toggle (inner detectors win the arena).
  Widget _subHeader(_SubSection sec, List<_SubSection> sections, bool expanded) {
    final syncing =
        sec.manual ? false : (s.isLive ? s.syncingSubscription : _syncSpinning);
    final testing = s.isLive ? s.testingServers : _pingSpinning;
    return HoverBuilder(
      builder: (context, hovered) => GestureDetector(
        key: Key('dash-sub-header-${sec.id}'),
        onTap: () => _toggleSection(sec, sections),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: C.stateChange,
            curve: C.easeStateChange,
            padding: const EdgeInsets.symmetric(
                horizontal: C.md, vertical: C.sm),
            decoration: BoxDecoration(
              color: C.surfaceContainer.withValues(alpha: hovered ? 0.85 : 0.60),
              borderRadius: BorderRadius.circular(C.rDefault),
              border: Border.all(
                  color: hovered
                      ? C.primary.withValues(alpha: 0.6)
                      : C.onSurfaceA(0.10)),
            ),
            child: Row(
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: C.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(C.rSm),
                    border: Border.all(color: C.onSurfaceA(0.15)),
                  ),
                  alignment: Alignment.center,
                  child: Text(sec.badge,
                      style: T.titleMd(color: C.primary)),
                ),
                const SizedBox(width: C.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(sec.name,
                          style: T.titleMd(color: C.onSurface),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                      Text(sec.detail,
                          style: T.monoSm(color: C.onSurfaceVariant),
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
                  _subAction(
                    key: Key('dash-sub-test-${sec.id}'),
                    icon: Icons.speed_outlined,
                    tip: 'Test all servers',
                    spinning: testing,
                    onTap: () {
                      final cb = s.onSubscriptionTestAll;
                      if (cb != null) {
                        cb(sec.id);
                      } else {
                        _pingAll();
                      }
                    },
                  ),
                  const SizedBox(width: C.xs),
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
                  duration: C.stateChange,
                  curve: C.easeStateChange,
                  child: const Icon(Icons.expand_more,
                      size: 18, color: C.onSurfaceVariant),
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
    for (final sec in sections) {
      final visible = sec.servers.where(_serverVisible).toList();
      if (filtering && visible.isEmpty) continue;
      if (out.isNotEmpty) out.add(const SizedBox(height: C.sm));
      final expanded = _sectionExpanded(sec, sections);
      out.add(_subHeader(sec, sections, expanded));
      if (expanded) {
        out.add(const SizedBox(height: C.sm));
        if (visible.isEmpty) {
          out.add(Padding(
            padding: const EdgeInsets.symmetric(
                horizontal: C.md, vertical: C.sm),
            child: Text('No servers in this subscription yet',
                style: T.monoSm(color: C.onSurfaceVariant)),
          ));
        }
        for (final srv in visible) {
          out.add(Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: _serverRow(srv),
          ));
        }
      }
    }
    return out;
  }

  // ------------------------------------------------------------------- servers
  Widget _serversPanel() {
    return _panelWithKey(
      'servers',
      Panel(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Text('Servers', style: T.headlineMd(color: C.onSurface)),
                const SizedBox(width: C.sm),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: C.sm, vertical: 2),
                  decoration: BoxDecoration(
                    color: C.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(C.rSm),
                    border: Border.all(color: C.onSurfaceA(0.10)),
                  ),
                  child: Text('${_servers.length}',
                      style: T.monoSm(color: C.onSurface)),
                ),
                const SizedBox(width: C.md),
                Expanded(
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Flexible(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 448),
                          child: DarkTextField(
                            key: const Key('dash-search'),
                            controller: _search,
                            hint: 'Search servers...',
                            search: true,
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                      ),
                      const SizedBox(width: C.sm),
                      HoverBuilder(
                        builder: (context, hovered) => GestureDetector(
                          onTap: _pingDisabled ? null : _pingAll,
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: AnimatedContainer(
                              duration: C.stateChange,
                              padding: const EdgeInsets.symmetric(
                                  horizontal: C.md, vertical: 6),
                              decoration: BoxDecoration(
                                color: hovered
                                    ? C.surfaceContainerHighest
                                    : C.surfaceContainerHigh
                                        .withValues(alpha: 0.85),
                                borderRadius: BorderRadius.circular(9999),
                                border: Border.all(
                                    color: hovered
                                        ? C.primary.withValues(alpha: 0.6)
                                        : C.onSurfaceA(0.15)),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _SpinningIcon(
                                      icon: _pingIcon,
                                      spinning: _pingSpinning,
                                      size: 15,
                                      color: C.primary),
                                  const SizedBox(width: C.xs),
                                  Text(_pingLabel,
                                      style: T.labelLg(color: C.onSurface)),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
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
                                  color: C.surfaceContainerHigh
                                      .withValues(alpha: 0.85),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                      color: hovered
                                          ? C.primary.withValues(alpha: 0.6)
                                          : C.onSurfaceA(0.15)),
                                ),
                                alignment: Alignment.center,
                                child: Icon(Icons.add,
                                    size: 15,
                                    color: hovered
                                        ? C.onSurface
                                        : C.onSurfaceVariant),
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
                    _filterTab(f.$2, _filter == f.$1,
                        () => setState(() => _filter = f.$1),
                        compact: constraints.maxWidth <= 700),
                  const Spacer(),
                  // The bundled-font metrics are wider than the
                  // design's Inter: drop the sort label when the row
                  // would overflow (narrow bento span).
                  if (constraints.maxWidth > 700)
                    Padding(
                      padding: const EdgeInsets.only(bottom: C.xs),
                      child: Text('Sort: Latency',
                          style: T.monoSm(color: C.onSurfaceVariant)),
                    ),
                ],
              ),
            ),
            Container(height: 1, color: C.onSurfaceA(0.10)),
            const SizedBox(height: C.md),
            Container(
              constraints: const BoxConstraints(maxHeight: 268),
              decoration: BoxDecoration(
                color: C.surfaceDim.withValues(alpha: 0.50),
                borderRadius: BorderRadius.circular(C.rDefault),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(C.rDefault),
                child: Scrollbar(
                  controller: _serverScroll,
                  child: SingleChildScrollView(
                    controller: _serverScroll,
                    padding: const EdgeInsets.all(C.sm),
                    child: Column(
                      children: [
                        if (_servers.where(_serverVisible).isEmpty ||
                            _sections().isEmpty)
                          Padding(
                            padding: const EdgeInsets.all(C.md),
                            child: Text(
                                'No servers yet — add a subscription to get started',
                                style: T.monoSm(color: C.onSurfaceVariant)),
                          ),
                        ..._sectionWidgets(),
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
          child: Container(
            padding: EdgeInsets.symmetric(
                horizontal: compact ? C.sm : C.md, vertical: C.xs),
            decoration: BoxDecoration(
              border: Border(
                  bottom: BorderSide(
                      color: active ? C.primaryContainer : Colors.transparent,
                      width: 2)),
            ),
            child: Text(label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: T.labelLg(
                    color: active
                        ? C.onSurface
                        : (hovered ? C.onSurface : C.onSurfaceVariant))),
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
    final selected =
        isActive && !srv.offline && (s.isConnected || !s.isLive);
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
            child: Opacity(
              opacity: srv.offline && !hovered ? 0.75 : 1,
              child: AnimatedContainer(
                duration: C.stateChange,
                curve: C.easeStateChange,
                padding: const EdgeInsets.symmetric(
                    horizontal: C.md, vertical: C.sm),
                decoration: BoxDecoration(
                  color: selected
                      ? C.surfaceContainerHigh.withValues(alpha: 0.95)
                      : (hovered && !srv.offline
                          ? C.surfaceContainer.withValues(alpha: 0.75)
                          : Colors.transparent),
                  borderRadius: BorderRadius.circular(C.rDefault),
                  border: Border.all(
                      color: selected
                          ? C.tertiary.withValues(alpha: 0.50)
                          : Colors.transparent),
                  boxShadow: selected
                      ? const [
                          BoxShadow(
                              color: Color(0xB3000000),
                              blurRadius: 24,
                              offset: Offset(0, 10),
                              spreadRadius: -4)
                        ]
                      : null,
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
                          child: Icon(
                            srv.fav ? Icons.star : Icons.star_outline,
                            size: 15,
                            color: srv.fav ? C.primary : C.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: C.md),
                    FlagView(code: srv.flag, width: 20),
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
                                    style: T.titleMd(color: C.onSurface)),
                              ),
                              if (selected) ...[
                                const SizedBox(width: C.sm),
                                Text('ACTIVE',
                                    style: T.monoSm(color: C.tertiary)),
                              ],
                            ],
                          ),
                          Text(srv.protocol,
                              style: T.monoSm(color: C.onSurfaceVariant)),
                        ],
                      ),
                    ),
                    _serverRight(srv, selected),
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
          Text('---', style: T.monoMd(color: C.error)),
          const SizedBox(width: C.md),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: 2),
            decoration: BoxDecoration(
              color: C.errorContainer.withValues(alpha: 0.40),
              borderRadius: BorderRadius.circular(C.rSm),
              border: Border.all(color: C.error.withValues(alpha: 0.40)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                    width: 6,
                    height: 6,
                    decoration: const BoxDecoration(
                        color: C.error, shape: BoxShape.circle)),
                const SizedBox(width: C.xs),
                Text('Offline', style: T.monoSm(color: C.error)),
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
          Text(srv.msText, style: T.monoMd(color: C.tertiary)),
          const SizedBox(width: C.md),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: C.md, vertical: 2),
            decoration: BoxDecoration(
              color: C.tertiaryContainer.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(9999),
              border: Border.all(color: C.tertiary.withValues(alpha: 0.40)),
            ),
            child: Text('Connected', style: T.monoSm(color: C.tertiary)),
          ),
        ],
      );
    }
    final msColor = srv.ms > 80 ? C.onSurfaceVariant : C.tertiary;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(srv.msText, style: T.monoMd(color: msColor)),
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
                  color: C.surfaceContainerHigh.withValues(alpha: 0.90),
                  borderRadius: BorderRadius.circular(9999),
                  border: Border.all(
                      color: hovered ? C.primary : C.onSurfaceA(0.15)),
                ),
                child: Text('Switch',
                    style: T.labelSm(color: hovered ? C.primary : C.onSurface)),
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
  void initState() {
    super.initState();
    if (widget.spinning) _c.repeat();
  }

  @override
  void didUpdateWidget(_SpinningIcon old) {
    super.didUpdateWidget(old);
    if (widget.spinning && !_c.isAnimating) {
      _c.repeat();
    } else if (!widget.spinning && _c.isAnimating) {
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
    if (!widget.spinning)
      return Icon(widget.icon, size: widget.size, color: widget.color);
    return RotationTransition(
      turns: _c,
      child: Icon(widget.icon, size: widget.size, color: widget.color),
    );
  }
}
