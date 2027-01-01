import 'package:flutter/material.dart';

import '../components/server_dialogs.dart';
import '../components/undo_delete.dart';
import '../components/update_banner.dart';
import '../components/subscription_card.dart';
import '../components/update_dialog.dart';
import '../models/connection_state.dart';
import '../models/server.dart';
import '../models/settings.dart';
import '../models/subscription.dart';
import '../models/update.dart';
import '../state/app_store.dart';
import '../utils/country.dart';
import '../widgets/common.dart';
import '../widgets/server_order.dart' show tr;
import 'state.dart';

/// Live [ConnectiveState]: proxies the real [AppStore] so the generated
/// Stitch pages render daemon truth (connection state, servers, traffic,
/// subscriptions, settings, logs) with zero visual changes, and routes
/// every control through the store's existing operations. Created by the
/// lib/pages wrappers (one per page) and by the desktop shell.
class StitchLiveState extends ConnectiveState {
  final AppStore store;
  @override
  String get themeMode => switch (store.settings.theme) {
        'light' => 'light',
        'system' => 'system',
        _ => 'dark'
      };
  bool _disposed = false;

  // Traffic history for the chart (newest last). Samples append on
  // store stats ticks (deduped by durationMs), capped like the old
  // dashboard's rolling window.
  final List<double> _downHist = [];
  final List<double> _upHist = [];
  final List<int> _histDurationsMs = [];
  int _lastDurationMs = -1;

  StitchLiveState(this.store) {
    store.addListener(_onStoreChanged);
    onToggleConnection = store.toggleConnection;
    onServerConnect = (id) => store.connectToServer(id);
    onToggleFavorite = (id) => store.toggleFavorite(id);
    onDelayTest = store.testServers;
    onDownloadTest = store.testDownload;
    onCancelTests = store.cancelTests;
    onSyncSubscription = () => store.updateSubscriptions(_liveSub()?.id);
    onSubscriptionUpdate = (id) => store.updateSubscriptions(id);
    onSubscriptionEdit = (ctx, id) => _manageSubscription(ctx, id, 'edit');
    onSubscriptionDelete = (ctx, id) => _manageSubscription(ctx, id, 'delete');
    onAddSubscription = (ctx) => showSubscriptionDialog(ctx, store, null);
    onSubscriptionMenu = _subscriptionMenu;
    onServerMenu = _serverMenu;
    // Iran Direct is a preset bundle (v2rayN guide steps 2+5): picking
    // it also selects proxy-aware DNS, which the backend renders as
    // the Iran DNS profile (Shecan for Iranian names, Cloudflare DoH
    // via proxy for the rest). Picking System DNS afterwards still
    // overrides it; picking any other routing mode leaves DNS alone.
    onRoutingModeChanged = (m) => store.updateSettings(store.settings.copyWith(
          routingMode: m,
          dnsMode: m == 'iran-direct' && store.settings.dnsMode != 'custom'
              ? 'proxy-aware'
              : store.settings.dnsMode,
        ));
    onDnsModeChanged = (m) => store.updateSettings(
        store.settings.copyWith(dnsMode: m == 'proxy' ? 'proxy-aware' : m));
    onSplitModeChanged = (m) => store.setSplitMode(m);
    onTunChanged =
        (v) => store.updateSettings(store.settings.copyWith(tunEnabled: v));
    onKillSwitchChanged =
        (v) => store.updateSettings(store.settings.copyWith(killSwitch: v));
    onAllowLanChanged =
        (v) => store.updateSettings(store.settings.copyWith(allowLan: v));
    onNotificationsChanged = (v) => store.setNotifications(v);
    onMtuChanged = (v) {
      if (v >= AppSettings.mtuMin && v <= AppSettings.mtuMax) {
        store.updateSettings(store.settings.copyWith(mtu: v));
      }
    };
    onAppToggled = (id, sel) => store.setSplitAppSelected(id, sel);
    onAddApp = (id) => store.addSplitApp(id);
    onRefreshApps = () => store.refreshRunningApps();
    onRefreshLogs = () => store.refreshLogs();
    onClearLogs = () => store.clearLogs();
    // No cache-only flush exists in the engine: rebuilding the
    // tunnel (reconnectToApply) recreates resolver state. Only
    // meaningful while connected; a no-op otherwise.
    onFlushDns = () {
      if (ConnectionStates.isConnected(store.connectionState)) {
        store.reconnectToApply();
      } else {
        // Was a silent no-op: say why instead of a dead button.
        store.lastError =
            'Connect first — flushing rebuilds the tunnel to clear resolver state.';
        store.notifyListeners();
      }
    };
    onThemeChanged =
        (mode) => store.updateSettings(store.settings.copyWith(theme: mode));
    onMixedPortChanged = (v) {
      if (v > 0 && v <= 65535) {
        store.updateSettings(store.settings.copyWith(mixedPort: v));
      }
    };
    onCheckForUpdates = (ctx) {
      if (store.updateAvailable) {
        showUpdateDialog(ctx, store);
      } else {
        store.checkForUpdates();
      }
    };
    onExportConfig = _exportConfig;
    onResetDefaults = _resetDefaults;
    onUpdateChannelChanged = (ch) =>
        store.updateSettings(store.settings.copyWith(updateChannel: ch));
    onUpdateAutoCheckChanged = (v) =>
        store.updateSettings(store.settings.copyWith(updateAutoCheck: v));
    onDismissError = store.dismissError;
    onReconnect = () => store.reconnect();
    onReconnectToApply = () => store.reconnectToApply();
    updateBannerBuilder = () =>
        Column(mainAxisSize: MainAxisSize.min, children: [
          if (store.firewallHeld)
            Builder(
                builder: (context) => ListTile(
                      leading: const Icon(Icons.shield_outlined),
                      title: Text(tr(
                          context,
                          'VPN stopped. The kill switch is still blocking traffic.',
                          'اتصال VPN قطع شد. کلید قطع اضطراری هنوز ترافیک را مسدود می‌کند.')),
                      trailing: TextButton(
                          onPressed: store.releaseFirewall,
                          child: Text(tr(
                              context, 'Release kill switch', 'رفع مسدودیت'))),
                    )),
          UpdateBanner(store: store),
        ]);
  }

  void _onStoreChanged() {
    if (_disposed) return;
    final st = store.stats;
    if (!ConnectionStates.hasSession(store.connectionState) ||
        st.durationMs == 0) {
      if (_downHist.isNotEmpty) {
        _downHist.clear();
        _upHist.clear();
        _histDurationsMs.clear();
        _lastDurationMs = -1;
      }
    } else if (st.durationMs != _lastDurationMs) {
      _lastDurationMs = st.durationMs;
      _downHist.add(st.downRate.toDouble());
      _upHist.add(st.upRate.toDouble());
      _histDurationsMs.add(st.durationMs);
      while (_downHist.length > 90) {
        _downHist.removeAt(0);
        _upHist.removeAt(0);
        _histDurationsMs.removeAt(0);
      }
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    store.removeListener(_onStoreChanged);
    super.dispose();
  }

  static String _clock(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';

  /// Display name for stitch rows: bundled-flag prefix stripped (the
  /// row draws FlagView), ⭐/♾️ VS16 stripped so Windows shaping keeps
  /// the glyph (mirrors ServerNameText's renderString rule).
  static String rowName(Server s) => stripLeadingFlag(s.displayName)
      .replaceAll('⭐️', '⭐')
      .replaceAll('♾️', '♾');

  static String flagOf(Server s) =>
      countryCodeOf(country: s.country, displayName: s.displayName) ?? '';

  Subscription? _liveSub() {
    for (final s in store.subscriptions) {
      if (s.enabled) return s;
    }
    return store.subscriptions.isEmpty ? null : store.subscriptions.first;
  }

  Server? _headlineServer() =>
      store.activeServer ??
      store.selectedServer ??
      (store.servers.where((s) => !s.isInfoEntry).firstOrNull);

  // --- connection getters (proxy the store) ---

  @override
  bool get isLive => true;

  @override
  bool get isConnected => ConnectionStates.isConnected(store.connectionState);

  @override
  bool get isReconnecting =>
      store.connectionState == ConnectionStates.reconnecting;

  @override
  bool get toggling =>
      store.connectionActionPending ||
      ConnectionStates.isBusy(store.connectionState);

  @override
  RobotMode get robotMode {
    if (toggling) {
      return RobotMode.connecting;
    }
    return isConnected ? RobotMode.connected : RobotMode.disconnected;
  }

  @override
  bool get tunOn => store.settings.tunEnabled;

  @override
  String get activeNode {
    final s = _headlineServer();
    return s == null
        ? 'No server'
        : store.private
            ? '••••'
            : rowName(s);
  }

  @override
  String get activeServerId => _headlineServer()?.id ?? '';

  @override
  String get activeMs {
    final label = store.headerLatency;
    if (label.isNotEmpty) return label;
    final s = _headlineServer();
    return s?.latencyLabel ?? 'n/a';
  }

  @override
  String get activeFlag {
    final s = _headlineServer();
    return s == null || store.private ? '' : flagOf(s);
  }

  @override
  String get activeProtocolLine {
    final s = _headlineServer();
    return s?.compactInfo ?? '—';
  }

  @override
  String get latencyBreakdownText {
    final s = _headlineServer();
    if (s == null) return '—';
    return '${store.private ? '••••' : rowName(s)} · ${s.health} · ${s.latencyLabel}';
  }

  // --- servers / subscription / logs / apps ---

  // Memoized row/subscription projections: the store REPLACES its
  // lists on refresh, so identical() is a sound invalidation key —
  // and the ~1Hz stats rebuilds (which don't touch the lists) reuse
  // the cached projections instead of re-mapping every row (the
  // dashboard getter used to mint fresh row objects per call, which
  // also broke identity-based contains() checks downstream).
  List<StitchServerRow>? _cachedLiveServers;
  List<dynamic>? _liveServersSrc;
  String _rowKey = '';
  List<StitchSubInfo>? _cachedLiveSubs;
  List<dynamic>? _liveSubsSrc;
  Object? _pins, _order;

  @override
  List<StitchServerRow>? get liveServers {
    final src = store.servers;
    final key =
        '${store.insights.revision}/${store.private}/${store.serverSort}/${store.recentServerIds.join(',')}';
    if (_cachedLiveServers != null &&
        identical(_liveServersSrc, src) &&
        key == _rowKey) {
      return _cachedLiveServers;
    }
    final built = [
      for (final s in store.applyServerView(
          src.where((s) => !s.isInfoEntry).toList(),
          filter: 'all'))
        StitchServerRow(
          id: s.id,
          name: store.private ? '••••' : rowName(s),
          health: s.health,
          score: store.insights.score(s, store.serverSort),
          ms: s.latencyMs,
          flag: store.private ? '' : flagOf(s),
          offline: s.health == 'unhealthy',
          fav: s.favorite,
          protocolLine: s.compactInfo,
          downloadLabel: s.downloadLabel,
          subscriptionId: s.subscriptionId,
        ),
    ];
    _cachedLiveServers = built;
    _liveServersSrc = src;
    _rowKey = key;
    return built;
  }

  StitchSubInfo _subInfo(Subscription sub) {
    if (store.private) {
      return StitchSubInfo(
          subId: sub.id,
          name: '••••',
          detail: '',
          usedText: '',
          percentText: '',
          fraction: 0,
          badgeLetter: '•');
    }
    final t = sub.traffic;
    final detailParts = <String>[
      '${sub.serverCount} servers',
      if (t.expiryLong().isNotEmpty) t.expiryLong(),
    ];
    return StitchSubInfo(
      subId: sub.id,
      name: sub.name,
      detail: detailParts.join(' · '),
      usedText: t.hasLimit || sub.traffic.usedBytes > 0
          ? t.usageShort()
          : 'No usage data',
      percentText: t.hasLimit ? '${(t.usedFraction * 100).round()}%' : '—',
      fraction: t.usedFraction,
      badgeLetter:
          sub.name.isEmpty ? 'C' : String.fromCharCode(sub.name.runes.first),
    );
  }

  @override
  StitchSubInfo? get liveSubscription {
    final sub = _liveSub();
    return sub == null ? null : _subInfo(sub);
  }

  @override
  List<StitchSubInfo>? get liveSubscriptions {
    final src = store.subscriptions;
    final pins = store.insights.group('pins'),
        order = store.insights.group('order');
    if (_cachedLiveSubs != null &&
        identical(_pins, pins) &&
        identical(_order, order) &&
        identical(_liveSubsSrc, src) &&
        _cachedLiveSubs!.every((s) => (s.name == '••••') == store.private)) {
      return _cachedLiveSubs;
    }
    final built = [for (final sub in store.orderedSubscriptions) _subInfo(sub)];
    _cachedLiveSubs = built;
    _liveSubsSrc = src;
    _pins = pins;
    _order = order;
    return built;
  }

  @override
  List<StitchLogRow>? get liveLogs => [
        for (final e in store.logs.reversed)
          StitchLogRow(_clock(e.at), e.levelName, e.message),
      ];

  @override
  List<StitchAppRow>? get liveApps => [
        for (final r in store.splitAppRows())
          StitchAppRow(
            id: r.id,
            name: r.name,
            count: r.running ? r.count : 0,
            checked: r.selected,
          ),
      ];

  // --- mode/settings getters ---

  @override
  String? get liveRoutingMode => store.settings.routingMode;

  @override
  String? get liveDnsMode => store.settings.dnsMode == 'proxy-aware'
      ? 'proxy'
      : store.settings.dnsMode;

  @override
  String? get liveSplitMode => store.settings.splitMode;

  @override
  bool? get liveTun => store.settings.tunEnabled;

  @override
  bool? get liveKillSwitch => store.settings.killSwitch;

  @override
  bool? get liveAllowLan => store.settings.allowLan;

  @override
  bool? get liveNotifications => store.notificationsEnabled;

  @override
  int? get liveMtu => store.settings.mtu;

  @override
  int? get liveMixedPort => store.settings.mixedPort;

  @override
  String? get errorText => store.private && store.lastError != null
      ? 'Operation failed. Check connection health.'
      : store.lastError;

  @override
  bool get busyDisconnecting =>
      store.connectionState == ConnectionStates.disconnecting;

  @override
  bool get backendAlive => store.backendAlive;

  @override
  bool get routingPendingReconnect => store.routingPendingReconnect;

  @override
  String get foreignTunText => store.foreignTun.join(', ');

  // --- traffic ---

  static String _rate(int bps) {
    if (bps <= 0) return '0.0 KB/s';
    if (bps < 1024) return '$bps B/s';
    if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(1)} KB/s';
    return '${(bps / 1048576).toStringAsFixed(1)} MB/s';
  }

  static String _total(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1073741824) return '${(bytes / 1048576).toStringAsFixed(2)} MB';
    return '${(bytes / 1073741824).toStringAsFixed(2)} GB';
  }

  static String _uptime(int ms) {
    if (ms <= 0) return '0m 00s';
    final s = ms ~/ 1000;
    final h = s ~/ 3600, m = (s % 3600) ~/ 60, sec = s % 60;
    if (h > 0) return '${h}h ${m.toString().padLeft(2, '0')}m';
    return '${m}m ${sec.toString().padLeft(2, '0')}s';
  }

  @override
  String get statDownText =>
      isConnected ? _rate(store.stats.downRate) : '0.0 KB/s';

  @override
  String get statUpText => isConnected ? _rate(store.stats.upRate) : '0.0 KB/s';

  @override
  String get sessionText => _total(store.stats.upTotal + store.stats.downTotal);

  @override
  String get uptimeText => _uptime(store.stats.durationMs);

  @override
  List<double> get chartUpValues => List.unmodifiable(_upHist);

  @override
  List<double> get chartDownValues => List.unmodifiable(_downHist);

  @override
  List<String> get chartTimeLabels {
    // Elapsed session time, one label per sample for hover and axis ticks.
    return [
      for (final ms in _histDurationsMs)
        Duration(milliseconds: ms).toString().split('.').first.padLeft(8, '0')
    ];
  }

  double get _chartMaxBps {
    var m = 0.0;
    for (final v in _downHist) {
      if (v > m) m = v;
    }
    for (final v in _upHist) {
      if (v > m) m = v;
    }
    final cur = store.stats.downRate > store.stats.upRate
        ? store.stats.downRate.toDouble()
        : store.stats.upRate.toDouble();
    return m > cur ? m : cur;
  }

  @override
  String get chartAxisTopText => _rate(_chartMaxBps.round());

  @override
  String get chartAxisMidText => _rate((_chartMaxBps / 2).round());

  @override
  bool get testingServers => store.testingServers.isNotEmpty;

  @override
  bool get testingDownload => store.testingDownload;

  @override
  bool isTestingServer(String id) => store.testingServers.contains(id);

  @override
  bool get syncingSubscription => store.updatingSubs.isNotEmpty;

  // --- updates ---

  @override
  String get updateSubtitle {
    if (store.updateAvailable && store.updateInfo != null) {
      return 'Connective Desktop v${store.updateInfo!.version} available';
    }
    final cur = store.updateCurrent.isEmpty ? '—' : store.updateCurrent;
    return 'Connective Desktop v$cur (latest)';
  }

  @override
  String get updateButtonLabel {
    final state = store.updateState;
    if (store.updateBusy) return UpdateStates.label(state);
    if (state == UpdateStates.available) return 'Update available';
    if (state == UpdateStates.updated) return 'Updated';
    if (state == UpdateStates.noUpdate) return 'Up to date';
    if (state == UpdateStates.failed ||
        state == UpdateStates.rolledBack ||
        state == UpdateStates.cancelled) {
      return 'Retry';
    }
    return 'Check Now';
  }

  @override
  bool get updateBusy => store.updateBusy;

  @override
  bool get updateAvailable => store.updateAvailable;

  @override
  String? get updateCurrentVersion =>
      store.updateCurrent.isEmpty ? null : store.updateCurrent;

  @override
  String? get updateChannel => store.settings.updateChannel;

  @override
  bool? get updateAutoCheck => store.settings.updateAutoCheck;

  // --- context menus / dialogs ---

  Future<void> _serverMenu(
      BuildContext ctx, Offset position, String serverId) async {
    Server? server;
    for (final s in store.servers) {
      if (s.id == serverId) server = s;
    }
    if (server == null || !ctx.mounted) return;
    final v = server;
    final choice = await showMenu<String>(
      context: ctx,
      position: RelativeRect.fromRect(
          Rect.fromLTWH(position.dx, position.dy, 0, 0), Rect.zero),
      items: [
        const PopupMenuItem(value: 'delay', child: Text('Real delay test')),
        PopupMenuItem(
            value: 'download',
            child: Text('Download speed test · ${store.downloadMB} MB')),
        const PopupMenuItem(value: 'edit', child: Text('Edit server')),
        const PopupMenuItem(value: 'duplicate', child: Text('Duplicate')),
        const PopupMenuItem(value: 'copy', child: Text('Copy share link')),
        const PopupMenuItem(value: 'delete', child: Text('Delete server')),
      ],
    );
    if (choice == null || !ctx.mounted) return;
    switch (choice) {
      case 'delay':
        await store.testServers([v.id]);
      case 'download':
        await store.testDownload([v.id]);
      case 'edit':
        await showServerEditor(ctx, store, v);
      case 'duplicate':
        await store.duplicateServer(v.id);
      case 'copy':
        final link = await store.exportServer(v.id);
        if (link != null && ctx.mounted) {
          await copyText(ctx, 'Share link', link);
        }
      case 'delete':
        final ok = await showConnectiveDialog<bool>(
              context: ctx,
              builder: (c) => AlertDialog(
                title: const Text('Delete server?'),
                content: Text('"${rowName(v)}" will be removed.'),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      child: const Text('Delete')),
                ],
              ),
            ) ??
            false;
        if (ok && ctx.mounted) await removeWithUndo(ctx, store, v.id);
    }
  }

  void _manageSubscription(BuildContext ctx, String id, String action) {
    final sub = store.subscriptions.where((s) => s.id == id).firstOrNull;
    if (sub != null) subscriptionMenu(ctx, store, sub, action);
  }

  Future<void> _subscriptionMenu(BuildContext ctx, Offset position) async {
    final sub = _liveSub();
    final choice = await showMenu<String>(
      context: ctx,
      position: RelativeRect.fromRect(
          Rect.fromLTWH(position.dx, position.dy, 0, 0), Rect.zero),
      items: [
        const PopupMenuItem(value: 'add-server', child: Text('Add server')),
        const PopupMenuItem(value: 'import', child: Text('Import server link')),
        if (sub != null) ...[
          const PopupMenuItem(value: 'test', child: Text('Real delay test')),
          PopupMenuItem(
              value: 'download',
              child: Text(
                  'Download speed test · ${store.downloadMB} MB per server')),
          const PopupMenuItem(value: 'edit', child: Text('Edit subscription')),
          const PopupMenuItem(
              value: 'delete', child: Text('Delete subscription')),
        ],
      ],
    );
    if (choice == null || !ctx.mounted) return;
    switch (choice) {
      case 'add-server':
        await showServerEditor(ctx, store, null);
      case 'import':
        if (await showImportDialog(ctx, store) && ctx.mounted) {
          store.showManualTab(true);
        }
      case 'test':
      case 'download':
      case 'edit':
      case 'delete':
        if (sub != null) await subscriptionMenu(ctx, store, sub, choice);
    }
  }

  Future<void> _exportConfig(BuildContext ctx) async {
    final id = store.selectedServerIdOrActive;
    if (id.isEmpty) {
      if (ctx.mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
            const SnackBar(content: Text('No server selected to export')));
      }
      return;
    }
    final link = await store.exportServer(id);
    if (link != null && ctx.mounted) {
      await copyText(ctx, 'Share link', link);
    }
  }

  Future<void> _resetDefaults(BuildContext ctx) async {
    final ok = await showConnectiveDialog<bool>(
          context: ctx,
          builder: (c) => AlertDialog(
            title: const Text('Reset all settings?'),
            content: const Text(
                'Ports, routing, TUN and update settings return to defaults. Servers and subscriptions are kept.'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(c, true),
                  child: const Text('Reset defaults')),
            ],
          ),
        ) ??
        false;
    if (ok) await store.updateSettings(const AppSettings());
  }
}
