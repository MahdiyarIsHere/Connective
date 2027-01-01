import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../services/scheduled_backup.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'insights.dart';

import 'package:launch_at_startup/launch_at_startup.dart';

import '../models/connection_state.dart';
import '../models/running_app.dart';
import '../models/server.dart';
import '../models/settings.dart';
import '../models/subscription.dart';
import '../models/stats.dart';
import '../models/update.dart';
import '../services/backend_client.dart';
import '../services/daemon_client.dart';
import '../services/notifier.dart';

/// Friendly error mapping (§19): backend technical errors become
/// understandable messages; details stay in Logs.
String friendlyError(Object e) {
  final msg = e.toString();
  if (msg.contains('elevation password required')) {
    return 'Restart Connective to update the background service.';
  }
  if (msg.contains('elevation prompt') || msg.contains('pkexec')) {
    return 'Administrator permission was unavailable. Check system authorization and try again.';
  }
  if (msg.contains('no servers available')) {
    return 'No servers yet. Add a subscription first.';
  }
  if (msg.contains('no server selected') ||
      msg.contains('AUTO selection removed')) {
    return 'Select a server first — Connective connects only to the '
        'server you pick.';
  }
  if (msg.contains('could not connect to')) {
    final m = RegExp(r'could not connect to ([^:.]+)').firstMatch(msg);
    final who = m != null ? m.group(1) : 'server';
    return 'Could not connect to $who. Check it is reachable, then '
        'connect again.';
  }
  if (msg.contains('Another VPN/TUN interface is active')) {
    // Backend safe-failure is already user-facing; show it verbatim
    // (truncated) instead of the generic TUN message.
    final short = msg.replaceFirst('Exception: ', '');
    return short.length > 260 ? '${short.substring(0, 260)}…' : short;
  }
  if (msg.contains('egress unexpectedly via TUN')) {
    // Proxy-only mode while a Connective device (connective0) still
    // owns the default route: another live session, or a stale tunnel
    // left behind by a crashed run. Not a device/elevation problem, so
    // it must be matched before the generic TUN message below.
    return 'A Connective tunnel is still active on this device. '
        'Disconnect it first, then connect again.';
  }
  if (msg.contains('TUN device') || msg.contains('TUN')) {
    return 'TUN setup failed (elevation or device issue). See Logs.';
  }
  if (msg.contains('conflicts with split tunneling')) {
    // Backend settings conflict (B4): contains "kill switch" too, so it
    // must be matched before the generic kill-switch failure below.
    return "Kill switch and split tunneling can't both be on. "
        'Turn one of them off.';
  }
  if (msg.contains('needs at least one package') ||
      msg.contains('needs at least one app')) {
    return 'Split tunneling is set to selected apps only, but no app '
        'is selected. Pick at least one app or turn split tunneling off.';
  }
  if (msg.contains('split app list exceeds')) {
    return 'Split tunnel list is full ($kMaxSplitApps apps). '
        'Remove some first.';
  }
  if (msg.contains('invalid app entry')) {
    return 'Not a usable app name. Enter an executable name like '
        '"firefox".';
  }
  if (msg.contains('kill switch')) {
    return 'Kill-switch setup failed. See Logs.';
  }
  if (msg.contains('subscription')) {
    return 'Subscription update failed. Check the URL and see Logs.';
  }
  if (msg.contains('already connected') || msg.contains('busy:')) {
    return 'A connection change is already in progress.';
  }
  if (msg.contains('server "') && msg.contains('not found')) {
    return 'That server no longer exists. Refresh subscriptions.';
  }
  if (msg.contains('belongs to a subscription')) {
    return 'Subscription servers return on next update. Remove the subscription instead.';
  }
  if (msg.contains('Disconnect first')) {
    return 'Disconnect before removing the active server.';
  }
  if (msg.contains('timed out')) {
    return 'The backend did not answer in time. Is connectived running?';
  }
  if (msg.contains('not connected to daemon') ||
      msg.contains('not connected to backend') ||
      msg.contains('daemon gone')) {
    return 'Lost connection to the backend. Retrying automatically…';
  }
  final short = msg.replaceFirst('Exception: ', '');
  return short.length > 220 ? '${short.substring(0, 220)}…' : short;
}

/// Dart mirror of backend apps.NormalizeAppID: basename, lowercase,
/// ".exe" stripped, charset `[a-z0-9._-+]`, max 128 chars. Returns null
/// when the input is not a usable app entry, so the routing page can
/// reject bad manual input before it round-trips through the daemon.
String? normalizeSplitAppId(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return null;
  s = s.replaceAll('\\', '/');
  while (s.length > 1 && s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  final slash = s.lastIndexOf('/');
  s = slash >= 0 ? s.substring(slash + 1) : s;
  s = s.trim();
  if (s.isEmpty || s == '.' || s == '/') return null;
  var lower = s.toLowerCase();
  if (lower.endsWith('.exe')) {
    lower = lower.substring(0, lower.length - 4);
  }
  if (lower.isEmpty || lower.length > 128) return null;
  for (final c in lower.codeUnits) {
    final ok = (c >= 0x61 && c <= 0x7a) // a-z
        ||
        (c >= 0x30 && c <= 0x39) // 0-9
        ||
        c == 0x2e || // .
        c == 0x5f || // _
        c == 0x2d || // -
        c == 0x2b; // +
    if (!ok) return null;
  }
  return lower;
}

typedef ServerImport = ({int added, int duplicates, int invalid});

/// Central UI store. Presentation state only; every mutation goes
/// through [BackendClient] (socket [DaemonClient] on desktop, channel
/// [AndroidBridge] on Android) and every state change originates from
/// backend events (docs/IPC_CONTRACT.md). All backend work stays
/// asynchronous; the UI thread never blocks (§18).
class AppStore extends ChangeNotifier {
  /// Swappable transport: desktop boots with [DaemonClient]; the
  /// Android entrypoint replaces it with [AndroidBridge] before boot.
  BackendClient client = DaemonClient();
  StreamSubscription<Map<String, dynamic>>? _events;
  Timer? _uiSaveDebounce;
  bool _disposed = false;
  final insights = Insights();
  StreamSubscription<List<ConnectivityResult>>? _networkEvents;
  Timer? _reminders,
      _networkDelay,
      _maintenance,
      _testDelay,
      _subscriptionTimer;
  final scheduledBackup = ScheduledBackup();
  static const mobileActions = MethodChannel('connective/actions');
  final _pendingRefreshTests = <String>{};
  final _sessionExpansion = <String, bool>{};
  bool _syncing = false;
  bool _startupSyncPending = false;
  final _lastSyncAttempts = <String, DateTime>{};
  int get downloadMB {
    final cellular = settings.option('mobileDownloadMB') as int;
    final normal = settings.option('downloadMB') as int;
    return network == 'mobile' && cellular > 0
        ? cellular
        : normal > 0
            ? normal
            : 10;
  }

  List<Subscription> get orderedSubscriptions {
    final pins = insights.group('pins'), order = insights.group('order');
    final original = {for (final (i, s) in subscriptions.indexed) s.id: i};
    int rank(String id) =>
        order[id] is int ? order[id] : order.length + original[id]!;
    return [...subscriptions]..sort((a, b) {
        final p = pins[a.id] == true, q = pins[b.id] == true;
        return p == q
            ? rank(a.id).compareTo(rank(b.id))
            : p
                ? -1
                : 1;
      });
  }

  bool? expandedGroup(String id) =>
      _sessionExpansion[id] ??
      (insights.flag('rememberGroups')
          ? insights.group('expandedGroups')[id] as bool?
          : null);
  void expandGroups(Map<String, bool> values) {
    _sessionExpansion.addAll(values);
    if (insights.flag('rememberGroups')) {
      insights.set('expandedGroups',
          <String, dynamic>{...insights.group('expandedGroups'), ...values});
    } else {
      notifyListeners();
    }
  }

  void resetGroups() {
    _sessionExpansion.clear();
    for (final key in ['expandedGroups', 'pins', 'order']) {
      insights.set(key, <String, dynamic>{});
    }
  }

  Future<bool> allowAutomaticConnection() async {
    if (Platform.isAndroid) {
      try {
        if (await mobileActions.invokeMethod<bool>('allowAuto') != true) {
          return false;
        }
      } on PlatformException {
        return false;
      } on MissingPluginException {
        return false;
      }
    }
    return !_disposed &&
        !quitInProgress &&
        !connectionActionPending &&
        connectionState == ConnectionStates.disconnected &&
        hasManualSelection;
  }

  Future<void> connectOnLaunch() async {
    if (settings.autoConnect && await allowAutomaticConnection()) {
      await toggleConnection();
    }
  }

  Future<void> syncMobileSubscriptions({bool startup = false}) async {
    if (startup) {
      _startupSyncPending = settings.updateOnStart && subscriptions.isNotEmpty;
    }
    if (!settings.updateOnStart) _startupSyncPending = false;
    if (_syncing ||
        !backendAlive ||
        _disposed ||
        quitInProgress ||
        (!_startupSyncPending && (startup || !settings.autoSyncSubs))) {
      return;
    }
    if (settings.option('subRoute') == 'vpn' &&
        !ConnectionStates.isConnected(connectionState)) {
      return;
    }
    final all = _startupSyncPending;
    _startupSyncPending = false;
    _syncing = true;
    try {
      for (final s in subscriptions) {
        if (_disposed || quitInProgress) break;
        if (!s.enabled || updatingSubs.containsKey(s.id)) continue;
        final now = DateTime.now();
        final previous = _lastSyncAttempts[s.id];
        final interval = s.updateIntervalMin > 0 && s.updateIntervalMin < 15
            ? s.updateIntervalMin
            : 15;
        if (!all &&
            (!s.due(now) ||
                previous != null &&
                    now.difference(previous) < Duration(minutes: interval))) {
          continue;
        }
        _lastSyncAttempts[s.id] = now;
        await updateSubscriptions(s.id);
      }
    } finally {
      _syncing = false;
    }
  }

  void _acceptSubscriptions(List raw, {bool snapshot = false}) {
    final next = [
      for (final e in raw)
        Subscription.fromJson(Map<String, dynamic>.from(e as Map))
    ];
    final old = {for (final s in subscriptions) s.id: s.lastUpdate};
    subscriptions = next;
    if (!insights.flag('testOnRefresh') || snapshot && old.isEmpty) return;
    for (final s in next) {
      if (s.enabled &&
          s.lastError.isEmpty &&
          s.lastUpdate != null &&
          s.lastUpdate!.year > 1 &&
          (old[s.id] == null || s.lastUpdate!.isAfter(old[s.id]!))) {
        _pendingRefreshTests.add(s.id);
      }
    }
    _scheduleTests();
  }

  void _scheduleTests() {
    if (_pendingRefreshTests.isEmpty || _disposed) return;
    _testDelay?.cancel();
    // Coalesce refreshes and let the matching server snapshots arrive.
    _testDelay = Timer(const Duration(milliseconds: 500), () {
      if (_disposed ||
          quitInProgress ||
          _testRun != null ||
          connectionActionPending ||
          ConnectionStates.isBusy(connectionState)) {
        return;
      }
      final targets = [
        for (final s in servers)
          if (_pendingRefreshTests.contains(s.subscriptionId) && !s.isInfoEntry)
            s.id
      ];
      _pendingRefreshTests.clear();
      if (targets.isNotEmpty && insights.flag('testOnRefresh')) {
        testServers(targets);
      }
    });
  }

  String network = 'unknown';
  bool get private => insights.flag('privacy');
  bool protectedRecords = false;
  bool sudoEnabled = false, sudoStored = false;
  bool _sudoBusy = false;
  int _sudoRevision = 0;
  bool get sudoBusy => _sudoBusy;

  Future<bool> changeSudoPassword(String? password) async {
    if (_sudoBusy || !Platform.isLinux) return false;
    _sudoRevision++;
    _sudoBusy = true;
    notifyListeners();
    try {
      final ok = password == null
          ? await client.call('auth.forget')
          : await client.call('auth.remember', {'password': password});
      if (ok != true) return false;
      sudoStored = sudoEnabled = password != null;
      return true;
    } catch (_) {
      // Deletion can disable use even if the keyring stays locked.
      // Only refresh flags. Never send credential errors to logs.
      await _refreshSudoStatus();
      return false;
    } finally {
      _sudoBusy = false;
      notifyListeners();
    }
  }

  Future<void> _refreshSudoStatus() async {
    final revision = _sudoRevision;
    try {
      final state = await client.call('state.get');
      if (revision == _sudoRevision &&
          state is Map &&
          state.containsKey('sudoStored')) {
        sudoStored = state['sudoStored'] == true;
        sudoEnabled = state['sudoEnabled'] == true;
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> enableKeyring() => _guarded(() async {
        protectedRecords = await client.call('keyring.enable') == true;
        notifyListeners();
      });
  AppSettings get activeSettings => _appliedRouting ?? settings;
  String get pathSummary =>
      '$network · ${activeSettings.tunEnabled ? 'TUN' : 'Proxy'} · ${activeSettings.routingMode} · ${activeSettings.dnsMode} DNS';
  Future<void> startInsights() async {
    await insights.load();
    if (_disposed) return;
    if (ConnectionStates.isConnected(connectionState)) {
      insights.rememberServer(activeServerId);
    }
    _insightsReady = true;
    serverSort = insights.value('sort', 'original');
    insights.addListener(notifyListeners);
    _checkAlerts();
    unawaited(scheduledBackup.runIfDue(this));
    if (Platform.isAndroid) {
      _subscriptionTimer = Timer.periodic(const Duration(minutes: 1),
          (_) => unawaited(syncMobileSubscriptions()));
    }
    _maintenance = Timer.periodic(const Duration(minutes: 15), (_) {
      if (quitInProgress || !backendAlive) return;
      unawaited(scheduledBackup.runIfDue(this));
      if (_pendingRefreshTests.isNotEmpty) {
        _scheduleTests();
        return;
      }
      if (insights.flag('retestFailed') &&
          _testRun == null &&
          !connectionActionPending &&
          network != 'none') {
        final failed = [
          for (final s in servers)
            if (!s.isInfoEntry && s.health == 'unhealthy') s.id
        ];
        if (failed.isNotEmpty) testServers(failed);
      }
    });
    _reminders = Timer.periodic(const Duration(hours: 1), (_) {
      insights.prune();
      _checkAlerts();
      if (insights.flag('autoTest') &&
          ['wifi', 'ethernet'].contains(network) &&
          _testRun == null &&
          !connectionActionPending &&
          !quitInProgress) {
        final favorites =
            servers.where((s) => s.favorite).map((s) => s.id).toList();
        if (favorites.isNotEmpty) testServers(favorites);
      }
    });
    try {
      _networkEvents = Connectivity()
          .onConnectivityChanged
          .listen(_networkChanged, onError: (_) {});
      _networkChanged(await Connectivity().checkConnectivity());
    } catch (_) {
      network = 'unknown';
    }
  }

  void _networkChanged(List<ConnectivityResult> links) {
    final type =
        links.where((e) => e != ConnectivityResult.vpn).firstOrNull?.name;
    if (_disposed || type == null) return;
    _networkDelay?.cancel();
    if (type == network) return;
    _networkDelay = Timer(const Duration(seconds: 2), () async {
      network = type;
      notifyListeners();
      if (type != 'none' &&
          !backendAlive &&
          !quitInProgress &&
          !Platform.isAndroid) {
        await reconnect();
      }
      if (_disposed || quitInProgress || network != type || !backendAlive) {
        return;
      }
      final profile = insights.group('profiles')[type];
      if (profile == null || type == 'none') return;
      await applyProfile(profile);
      if (_disposed || network != type || lastError != null || quitInProgress) {
        return;
      }
      if (profile['connect'] == true &&
          identical(profile, insights.group('profiles')[type]) &&
          !connectionActionPending &&
          await allowAutomaticConnection()) {
        await toggleConnection();
      }
    });
  }

  Future<void> applyProfile(Map profile) async {
    await updateSettings(settings.copyWith(
        routingMode: profile['routingMode'],
        dnsMode: profile['dnsMode'],
        killSwitch: profile['killSwitch'],
        tunEnabled: profile['tunEnabled'],
        splitMode: profile['splitMode'],
        splitApps: List<String>.from(profile['splitApps']),
        domainRules: List<String>.from(profile['domainRules']),
        mtu: profile['mtu'] is int ? profile['mtu'] : null));
    if (lastError == null && !_disposed) setServerSort(profile['sort']);
  }

  void _checkAlerts() {
    if (!_insightsReady) return;
    if (!notificationsEnabled || insights.flag('muteReminders')) return;
    for (final sub in subscriptions.where((s) => s.enabled)) {
      final notices = insights.reminders(sub, DateTime.now());
      if (notices.isNotEmpty) {
        _notify(
            private || insights.flag('lock')
                ? 'Connective'
                : 'Connective · ${sub.name}',
            notices.join(' · '));
      }
    }
  }

  bool _insightsReady = false;
  Future<void>? _connectFuture;

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  // --- connection ---
  String connectionState = ConnectionStates.unknown;
  bool _killSwitchActive = false;
  bool get firewallHeld =>
      _killSwitchActive && connectionState == ConnectionStates.error;

  Future<void> releaseFirewall() async {
    if (!firewallHeld || connectionActionPending) return;
    await _guarded(() async {
      await client.call('connection.disconnect');
    });
  }

  /// Connected (or last-connected) server reported by the daemon state
  /// machine (`state.get` → `server`, `event.state` → `server`).
  String activeServerId = '';

  /// Manual user selection (`state.get` → `selectedServer`,
  /// `servers.select` result). Distinct from [activeServerId] so the
  /// Dashboard can show "CONNECTED: X" vs "SELECTED: Y" side by side.
  /// Empty means no server has been picked yet (there is no AUTO
  /// mode to fall back to).
  String selectedServerId = '';
  String? lastError;

  /// Routing settings in effect when the running tunnel was built
  /// (retained through in-place recovery). Compared against [settings] by
  /// [routingPendingReconnect] to drive the dashboard's
  /// "reconnect to apply" banner — routing/TUN/DNS/kill-switch/split
  /// changes only take effect on the next connect (§9, §10).
  AppSettings? _appliedRouting;

  void _trackAppliedRouting(String previous) {
    if (ConnectionStates.hasSession(connectionState)) {
      // A full rebuild passes through connecting and applying-routing;
      // a successful retry goes directly from reconnecting to connected.
      if (_appliedRouting == null || !ConnectionStates.hasSession(previous)) {
        _appliedRouting = settings;
      }
    } else if (!ConnectionStates.isBusy(connectionState)) {
      _appliedRouting = null;
    }
  }

  int _stateRevision = 0;
  int _selectionRevision = 0;
  int _serversRevision = 0;

  /// Comparable projection of the routing-relevant settings fields.
  static List<Object?> _routingFingerprint(AppSettings s) => [
        s.routingMode,
        s.dnsMode,
        s.tunEnabled,
        s.killSwitch,
        s.splitMode,
        s.splitApps.join('\n'),
        s.domainRules.join('\n'),
        s.perAppServers,
        if (s.perAppServers) jsonEncode(s.appRoutes),
        s.mtu,
        s.corePath,
        s.mixedPort,
        s.clashApiPort,
        s.allowLan,
        s.healthIntervalSec,
        s.connectionTestUrl,
        for (final k in [
          'stack',
          'remoteDns',
          'localDns',
          'ipStrategy',
          'dnsCacheSec',
          'blockQuic',
          'lanMode',
          'autoMtu',
          'logLevel',
          'disableRecovery',
          'retryLimit',
          'failureThreshold',
          'resumeAfterSleep',
          'reconnectSec'
        ])
          s.option(k),
      ];

  /// True while connected with saved routing settings that differ from
  /// the ones the running tunnel was built with.
  bool get routingPendingReconnect {
    final applied = _appliedRouting;
    if (applied == null) return false;
    if (!ConnectionStates.isConnected(connectionState)) return false;
    return !listEquals(
        _routingFingerprint(settings), _routingFingerprint(applied));
  }

  /// Foreign tunnel devices visible on the host (another VPN running).
  /// Informational: connecting may conflict; the backend still fails
  /// safely instead of corrupting routes.
  List<String> foreignTun = const [];

  /// Dismiss the current error banner.
  void dismissError() {
    lastError = null;
    notifyListeners();
  }

  /// Set the log viewer minimum level.
  void setLogLevel(int v) {
    logMinLevel = v;
    notifyListeners();
  }

  // --- data ---
  List<Subscription> subscriptions = const [];
  List<Server> servers = const [];
  AppSettings settings = const AppSettings();
  TrafficStats stats = const TrafficStats();
  List<LogEntry> logs = const [];

  // --- updates (backend-owned; see internal/update) ---
  String updateState = UpdateStates.idle;
  UpdateInfo? updateInfo;
  UpdateProgress updateProgress = const UpdateProgress();
  String? updateError;
  String updateChannel = 'stable';
  String updateCurrent = '';
  int updateLastCheck = 0;
  bool updateStaged = false;

  bool get updateAvailable =>
      updateState == UpdateStates.available && updateInfo != null;
  bool get updateBusy => UpdateStates.isBusy(updateState);

  /// Set by the app shell (main.dart): quit UI + owned backend, used
  /// by the update-restart flow. Unset in widget tests (no-op there).
  Future<void> Function()? quitApp;

  /// Close the app so the detached installer can replace it.
  Future<void> restartForUpdate() async {
    await quitApp?.call();
  }

  // --- presentation ---
  final Map<String, bool> subscriptionExpanded = {};
  final Set<String> expandedServers = {};
  final Set<String> testingServers = {};
  String? _testRun;
  String? _sentTest;
  static int _testSequence = 0;
  Future<void>? _startingTest;
  String? _serviceRun;
  String? get serviceRun => _serviceRun;
  String? _serviceStartError;
  String? get serviceStartError => _serviceStartError;
  bool get testingServices => _testRun != null && _testRun == _serviceRun;
  final serviceResults = <String, List<Map<String, dynamic>>>{};
  bool testingDownload = false;
  final Map<String, bool> updatingSubs = {};
  String serverSearch = '';
  int logMinLevel = 0;

  /// Dashboard server list controls (UI-local, no backend changes).
  /// Filters: all | healthy | favorites | fastest | recent.
  /// Sorting options are defined in sortLabels.
  String serverFilter = 'all';
  String serverSort = 'latency';

  // A manual-only installation should open directly on its existing rows.
  // This is a view preference, independent of the pinned server and tunnel.
  bool? _manualTab;
  bool get manualTab =>
      _manualTab ??
      (subscriptions.isEmpty && servers.any((s) => !s.isInfoEntry));

  void showManualTab(bool value) {
    _manualTab = value;
    serverFilter = 'all';
    notifyListeners();
  }

  List<String> get recentServerIds => insights.recentServerIds;

  void setServerFilter(String v) {
    serverFilter = v;
    notifyListeners();
  }

  void setServerSort(String v) {
    if (['fastest', 'recent'].contains(serverFilter)) serverFilter = 'all';
    serverSort = v;
    if (_insightsReady) insights.set('sort', v);
    notifyListeners();
  }

  /// Apply search + filter + sort to a server list (presentation only).
  List<Server> applyServerView(List<Server> input,
      {String query = '', String? filter}) {
    final serverFilter = filter ?? this.serverFilter;
    var out = [...input];
    final q = query.trim().toLowerCase();
    if (q.isNotEmpty) {
      out = out.where((s) {
        final sub = _subName(s.subscriptionId).toLowerCase();
        return s.displayName.toLowerCase().contains(q) ||
            s.country.toLowerCase().contains(q) ||
            s.address.toLowerCase().contains(q) ||
            s.protocol.toLowerCase().contains(q) ||
            sub.contains(q);
      }).toList();
    }
    // "Fastest" and "Recently used" define their own order — the chip
    // *is* the sort. Applying the Sort menu on top of them would hand
    // back the first 20 alphabetically (fastest) or recency in
    // latency order (recent), which is not what the chip promises.
    if (serverFilter == 'fastest') {
      out = out
          .where((s) => s.latencyMs >= 0 && s.health != 'unhealthy')
          .toList()
        ..sort((a, b) => _latencyRank(a).compareTo(_latencyRank(b)));
      return out.length > 20 ? out.sublist(0, 20) : out;
    }
    if (serverFilter == 'recent') {
      final order = {for (final (i, id) in recentServerIds.indexed) id: i};
      final seen = out.where((s) => order.containsKey(s.id)).toList();
      seen.sort((a, b) => order[a.id]!.compareTo(order[b.id]!));
      return seen;
    }
    switch (serverFilter) {
      case 'healthy':
        out = out.where((s) => s.health == 'healthy').toList();
        break;
      case 'favorites':
        out = out.where((s) => s.favorite).toList();
        break;
      default:
        break;
    }
    switch (serverSort) {
      case 'original':
        return out;
      case 'country':
        out.sort((a, b) => a.country.compareTo(b.country));
      case 'favorites':
        out.sort((a, b) => (b.favorite ? 1 : 0) - (a.favorite ? 1 : 0));
      case 'download':
        out.sort((a, b) => b.downloadBps.compareTo(a.downloadBps));
      case 'recent':
        final order = {for (final (i, id) in recentServerIds.indexed) id: i};
        out.sort(
            (a, b) => (order[a.id] ?? 9999).compareTo(order[b.id] ?? 9999));
      case 'balanced' || 'gaming' || 'stable' || 'streaming':
        final scores = {
          for (final s in out) s.id: insights.score(s, serverSort) ?? -1
        };
        out.sort((a, b) => scores[b.id]!.compareTo(scores[a.id]!));
      case 'name':
        out.sort((a, b) =>
            a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()));
        break;
      case 'load':
        out.sort((a, b) {
          final h = a.healthWeight.compareTo(b.healthWeight);
          if (h != 0) return h;
          return _latencyRank(a).compareTo(_latencyRank(b));
        });
        break;
      default: // latency
        out.sort((a, b) => _latencyRank(a).compareTo(_latencyRank(b)));
        break;
    }
    return out;
  }

  static int _latencyRank(Server s) => s.latencyMs < 0 ? 1 << 30 : s.latencyMs;

  /// Toggle a server's favorite flag via the existing servers.update
  /// path (no new backend logic).
  Future<void> toggleFavorite(String id) => _guarded(() async {
        Server? found;
        for (final s in servers) {
          if (s.id == id) found = s;
        }
        if (found == null) return;
        final next = found.copyWith(favorite: !found.favorite);
        await client.call('servers.update', {'server': next.toJson()});
        await refreshServers();
      });

  /// UI-local preferences (persisted via ui.get/ui.update, no backend
  /// changes needed — presentation concerns only).
  bool notificationsEnabled = true;
  bool launchOnLogin = false;

  bool get backendAlive => _backendAlive;
  bool _backendAlive = false;
  String? _socketPath;
  bool _desktopSnapshotPending = false;

  /// Set by the app shell when an intentional quit begins: suppresses
  /// auto-reconnect (a closing client looks exactly like a dropped one).
  bool quitInProgress = false;

  Timer? _autoRetryTimer;
  int _autoRetryAttempts = 0;

  /// Backoff between automatic reconnect attempts after the backend
  /// transport dies: 1s, 2s, 4s, 8s, then 15s steady-state. Pure —
  /// unit-tested.
  static Duration autoRetryDelay(int attempt) {
    const delays = [1, 2, 4, 8, 15];
    final i = attempt.clamp(0, delays.length - 1);
    return Duration(seconds: delays[i]);
  }

  /// Funnel for every transport-death observation: mark dead and start
  /// (or keep) the self-heal loop. A dead backend must fix itself —
  /// reconnect respawns the daemon via [ensureBackend], so the user
  /// never has to restart the app (the pre-fix behavior that stranded
  /// long-running sessions on "Backend unavailable" forever).
  void _backendDied() {
    _backendAlive = false;
    if (_testRun != null) _finishTests();
    _scheduleAutoReconnect();
  }

  void _cancelAutoRetry() {
    _autoRetryTimer?.cancel();
    _autoRetryTimer = null;
  }

  void _scheduleAutoReconnect() {
    if (_disposed || quitInProgress || _autoRetryTimer != null) return;
    _autoRetryTimer = Timer(autoRetryDelay(_autoRetryAttempts), () {
      _autoRetryTimer = null;
      _attemptAutoReconnect();
    });
  }

  Future<void> _attemptAutoReconnect() async {
    if (_disposed || quitInProgress || _backendAlive) return;
    _autoRetryAttempts++;
    await _reconnectInner();
    if (_disposed || quitInProgress || _backendAlive) {
      if (_backendAlive) _autoRetryAttempts = 0;
      return;
    }
    // Still dead: the failure path already scheduled the next attempt
    // via _backendDied; this is the belt-and-braces re-arm.
    _scheduleAutoReconnect();
  }

  bool isExpandedSub(String id) => subscriptionExpanded[id] ?? true;
  bool isExpandedServer(String id) => expandedServers.contains(id);

  void toggleSubscription(String id) {
    subscriptionExpanded[id] = !isExpandedSub(id);
    notifyListeners();
    persistUi();
  }

  void toggleServer(String id) {
    if (!isExpandedServer(id)) {
      expandedServers.add(id);
    } else {
      expandedServers.remove(id);
    }
    notifyListeners();
  }

  List<Server> serversOf(String subscriptionId) =>
      servers.where((s) => s.subscriptionId == subscriptionId).toList();

  List<Server> get localServers =>
      servers.where((s) => s.subscriptionId.isEmpty).toList();

  Server? get activeServer {
    for (final s in servers) {
      if (s.id == activeServerId) return s;
    }
    return null;
  }

  /// The manually selected server (null when nothing is selected or
  /// the selection no longer exists, e.g. after a subscription refresh).
  Server? get selectedServer {
    if (selectedServerId.isEmpty) return null;
    for (final s in servers) {
      if (s.id == selectedServerId) return s;
    }
    return null;
  }

  /// What a Connect press would use: the manual selection, falling
  /// back to the active (currently connected) server when the stored
  /// selection vanished. Never an automatic best-server pick.
  Server? get connectTarget {
    return selectedServer ?? activeServer;
  }

  /// True when the user picked a specific server that still exists.
  bool get hasManualSelection => selectedServer != null;

  /// Latency label for the connection header: prefers the connected
  /// server, then the manual selection, else nothing.
  String get headerLatency {
    final a = activeServer;
    if (a != null && a.latencyMs >= 0) return a.latencyLabel;
    final t = selectedServer;
    if (t != null) return t.latencyLabel;
    return '';
  }

  String _subName(String id) {
    for (final s in subscriptions) {
      if (s.id == id) return s.name;
    }
    return '';
  }

  String subscriptionName(String id) {
    final n = _subName(id);
    return n.isEmpty ? 'Local' : n;
  }

  // --- lifecycle ---

  /// Keep the address for Retry even when startup failed before IPC bound.
  void backendStartupFailed(String address, String message,
      {bool retry = false}) {
    _socketPath = address;
    _desktopSnapshotPending = true;
    lastError = message;
    _backendAlive = false;
    if (retry) _scheduleAutoReconnect();
    notifyListeners();
  }

  /// Connect the socket, attach events, load everything.
  Future<void> boot(String socketPath) async {
    _socketPath = socketPath;
    _desktopSnapshotPending = true;
    await _ensureConnected(socketPath);
    _backendAlive = true;
    attachEvents();
    await refreshAll();
    await _loadDesktopSnapshot();
  }

  Future<void> _loadDesktopSnapshot() async {
    if (!_desktopSnapshotPending ||
        !_backendAlive ||
        _disposed ||
        quitInProgress) {
      return;
    }
    await loadUiState();
    // Desktop only (Android boot never calls boot()): initialize the
    // autostart toggle from the OS registration instead of always
    // showing off — previously nothing called refreshLoginState(), so
    // an enabled autostart rendered disabled and couldn't be turned
    // off without toggling on first.
    if (!Platform.isAndroid) await refreshLoginState();
    await refreshLogs();
    await refreshUpdateStatus();
    if (_backendAlive) _desktopSnapshotPending = false;
  }

  /// Single-flight connect: one IPC connection at a time, never parallel.
  Future<void> _ensureConnected(String socketPath) {
    final inFlight = _connectFuture;
    if (inFlight != null) return inFlight;
    final f = client.connect(socketPath);
    _connectFuture = f;
    return f.whenComplete(() {
      if (identical(_connectFuture, f)) _connectFuture = null;
    });
  }

  /// Set by the app shell (main.dart): respawn the daemon when it died
  /// (launcher.ensure). Null in tests / Android, where reconnect simply
  /// re-dials the known socket.
  Future<bool> Function()? ensureBackend;

  void attachEvents() {
    // Notification failure/tap surfacing (bug42): failures land in
    // lastError (visible), taps refresh state (the app is being
    // brought foreground by the OS anyway).
    Notifier.onFailure = (m) {
      if (!_disposed) {
        lastError = m;
        notifyListeners();
      }
    };
    Notifier.onResponse = (_) {
      if (!_disposed) unawaited(refreshAll());
    };
    _events?.cancel();
    _events = client.events.listen(
      applyEvent,
      // A dead daemon must never leave a frozen "connected" UI: the
      // transport signals death here (DaemonClient._drop addError), so
      // idle screens flip to backend-dead immediately instead of only
      // after the next user-triggered call fails.
      onError: (Object _, StackTrace __) {
        if (!_disposed) {
          _backendDied();
          notifyListeners();
        }
      },
      onDone: () {
        if (!_disposed) {
          _backendDied();
          notifyListeners();
        }
      },
    );
  }

  void applyEvent(Map<String, dynamic> frame) {
    final type = frame['type'] as String? ?? '';
    final p = frame['payload'];
    switch (type) {
      case 'event.state':
        if (p is Map) {
          _stateRevision++;
          final m = Map<String, dynamic>.from(p);
          final prev = connectionState;
          connectionState = m['to'] as String? ?? connectionState;
          _killSwitchActive = m['killSwitchActive'] == true;
          _trackAppliedRouting(prev);
          final srv = m['server'] as String?;
          final previousServer = activeServerId;
          final eventServer = srv?.isNotEmpty == true
              ? srv!
              : previousServer.isNotEmpty
                  ? previousServer
                  : selectedServerId;
          insights.transition(
              prev,
              connectionState,
              ConnectionStates.isConnected(prev) && previousServer.isNotEmpty
                  ? previousServer
                  : eventServer,
              path: pathSummary);
          if (ConnectionStates.isConnected(connectionState) ||
              ConnectionStates.isBusy(connectionState)) {
            if (srv != null && srv.isNotEmpty) {
              activeServerId = srv;
              if (prev == connectionState &&
                  ConnectionStates.isConnected(prev) &&
                  srv != previousServer) {
                insights.rememberServer(srv);
              }
            }
          } else {
            // Settled disconnected/error: drop the stale active id
            // instead of keeping the last server forever.
            activeServerId = '';
          }
          // Clear errors only on a successful connection. Clearing
          // on every settle raced _guarded: the backend's final
          // disconnected transition could arrive AFTER the connect
          // call's error was stored, silently wiping the reason the
          // connect failed (user saw a bare "disconnected").
          if (ConnectionStates.isConnected(connectionState)) {
            lastError = null;
            if (_startupSyncPending) unawaited(syncMobileSubscriptions());
          }
          if (!ConnectionStates.isBusy(connectionState)) _scheduleTests();
          _announceTransition(
              prev, connectionState, m['reason']?.toString() ?? '');
          notifyListeners();
        }
      case 'event.testSnapshot':
        if (p is Map &&
            _testRun != null &&
            p['runId'] == _testRun &&
            !testingServices) {
          applyEvent({'type': 'event.servers', 'payload': p['servers']});
        }
      case 'event.servers':
        if (p is List) {
          _serversRevision++;
          servers = [
            for (final e in p)
              Server.fromJson(Map<String, dynamic>.from(e as Map))
          ];
          testingServers.retainAll(servers.map((s) => s.id));
          notifyListeners();
        }
      case 'event.subscriptions':
        if (p is List) {
          _acceptSubscriptions(p);
          _checkAlerts();
          notifyListeners();
        }
      case 'event.stats':
        if (p is Map) {
          stats = TrafficStats.fromJson(Map<String, dynamic>.from(p));
          insights.traffic(activeServer, stats);
          notifyListeners();
        }
      case 'event.service':
        if (p is Map &&
            testingServices &&
            p['runId'] == _testRun &&
            p['checks'] is List &&
            testingServers.remove(p['serverId'])) {
          serviceResults[p['serverId'] as String] = [
            for (final row in (p['checks'] as List).whereType<Map>())
              Map<String, dynamic>.from(row)
          ];
          notifyListeners();
        }
      case 'event.health':
        if (p is Map) {
          final m = Map<String, dynamic>.from(p);
          // A cancelled or superseded run can still have queued bridge events.
          if (m['runId'] != null &&
              (m['runId'] != _testRun || testingServices)) {
            return;
          }
          _serversRevision++;
          final id = m['serverId'] as String? ?? '';
          if (m.containsKey('latencyMs') || m.containsKey('downloadBps')) {
            final download = testingDownload && m['runId'] != null;
            final ms = (m['latencyMs'] as num?)?.toInt();
            final speed = (m['downloadBps'] as num?)?.toInt();
            insights.sample(id,
                ok: download
                    ? (speed ?? 0) > 0
                    : m['health'] != 'unhealthy' && (ms ?? -1) >= 0,
                ms: download ? null : ms,
                speed: download ? speed : null);
          }
          servers = [
            for (final s in servers)
              if (s.id != id) s else _withHealth(s, m),
          ];
          if (m['runId'] == _testRun) testingServers.remove(id);
          notifyListeners();
        }
      case 'event.testsDone':
        if (_testRun != null && p is Map && p['runId'] == _testRun) {
          _finishTests();
        }
      case 'event.log':
        if (p is Map) {
          final e = LogEntry.fromJson(Map<String, dynamic>.from(p));
          logs = [...logs, e];
          if (logs.length > 2000) logs = logs.sublist(logs.length - 2000);
          notifyListeners();
        }
      case 'event.update':
        if (p is Map) {
          applyUpdateStatus(Map<String, dynamic>.from(p));
        }
    }
  }

  /// Announce user-meaningful transitions (§6, §23). Only genuine
  /// state changes notify — never progress noise.
  void _announceTransition(String prev, String next, String reason) {
    if (prev == next) return;
    if (Platform.isAndroid &&
        insights.flag('vibrate') &&
        [
          ConnectionStates.connected,
          ConnectionStates.error,
          ConnectionStates.disconnected
        ].contains(next)) {
      unawaited(mobileActions.invokeMethod<void>('vibrate').catchError((_) {}));
    }
    // Never forward raw network errors or URLs to the lock screen.
    final detail = switch (reason.toLowerCase()) {
      final r when r.contains('revoke') => 'Android revoked VPN access.',
      final r when r.contains('health') || r.contains('outbound') =>
        'The server stopped responding to health checks.',
      final r when r.contains('network') =>
        'The underlying network changed or became unavailable.',
      final r when r.contains('core') => 'The VPN core stopped.',
      _ => 'The connection dropped.',
    };
    final details =
        insights.flag('reasons') && !private && !insights.flag('lock');
    final name =
        private || insights.flag('lock') ? '' : activeServer?.displayName ?? '';
    if (next == ConnectionStates.connected) {
      _notify('Connective: connected',
          name.isEmpty ? 'VPN is active.' : 'Connected via $name.');
    } else if (details &&
        next == ConnectionStates.reconnecting &&
        ConnectionStates.isConnected(prev)) {
      _notify('Connective: reconnecting', detail);
    } else if (next == ConnectionStates.error &&
        ConnectionStates.hasSession(prev)) {
      _notify('Connective: disconnected unexpectedly',
          details ? detail : 'The connection dropped.');
    }
  }

  Server _withHealth(Server s, Map<String, dynamic> m) => s.copyWith(
        latencyMs: (m['latencyMs'] as num?)?.toInt(),
        downloadBps: (m['downloadBps'] as num?)?.toInt(),
        health: m['health'] as String?,
      );

  Future<void> _guarded(Future<void> Function() fn,
      {bool clearError = true, bool connecting = false}) async {
    try {
      await fn();
      if (_disposed || quitInProgress) return;
      // Success clears stale errors (bug47): previously lastError
      // survived until the next connected transition, so the NEXT
      // operation's success path toasted the PREVIOUS failure.
      if (clearError && lastError != null) {
        lastError = null;
        notifyListeners();
      }
      if (!_backendAlive) {
        _backendAlive = true;
        _autoRetryAttempts = 0;
        _cancelAutoRetry();
        notifyListeners();
      }
    } catch (e) {
      if (_disposed || quitInProgress) return;
      // Only transport failures mean the backend is gone. Application
      // errors (bad link, no servers, sing-box missing, guards) prove
      // the backend answered — it must NOT flip the "Backend
      // unavailable" banner, or every failed connect looks like a dead
      // backend (§7).
      if (_isTransportError(e)) {
        _backendDied();
      }
      final message = friendlyError(e);
      if (connecting) _logConnectFailure(message);
      lastError = message;
      notifyListeners();
    }
  }

  /// [_guarded] with an outcome for interactive callers. Performs the
  /// same backend-health bookkeeping, but returns a user-facing error
  /// message instead of only reporting it through [lastError]; null
  /// means success.
  ///
  /// If the transport is detached, one [reconnect] is attempted first so
  /// a dialog can recover from a transient drop rather than closing as
  /// though it had saved.
  Future<String?> _guardedResult(Future<void> Function() fn,
      {bool Function()? current}) async {
    if (!client.isConnected) {
      await reconnect();
      if (current != null && !current()) return null;
      if (!client.isConnected) {
        const msg = 'Lost connection to the backend. Retrying automatically…';
        lastError = msg;
        notifyListeners();
        return msg;
      }
    }
    try {
      await fn();
      if (current != null && !current()) return null;
      if (lastError != null) {
        lastError = null;
        notifyListeners();
      }
      if (!_backendAlive) {
        _backendAlive = true;
        _autoRetryAttempts = 0;
        _cancelAutoRetry();
        notifyListeners();
      }
      return null;
    } catch (e) {
      if (current != null && !current()) return null;
      // Same policy as [_guarded]: only transport failures mean the
      // backend is gone; application errors prove it answered.
      if (_isTransportError(e)) {
        _backendDied();
      }
      final msg = friendlyError(e);
      lastError = msg;
      notifyListeners();
      return msg;
    }
  }

  /// True when [e] signals a broken IPC channel rather than a
  /// backend-reported application error.
  static bool _isTransportError(Object e) {
    if (e is TimeoutException) return true;
    if (e is SocketException) return true;
    if (e is OSError) return true;
    if (e is StateError) {
      final m = e.message;
      return m.contains('not connected to daemon') ||
          m.contains('not connected to backend') ||
          m.contains('backend unavailable') ||
          m.contains('daemon gone');
    }
    final s = e.toString();
    return s.contains('not connected to daemon') ||
        s.contains('not connected to backend') ||
        s.contains('backend unavailable') ||
        s.contains('daemon gone');
  }

  /// Re-establish the backend connection (after death or at retry).
  /// Safe to call repeatedly; never issues duplicate commands. A manual
  /// call supersedes any pending auto-retry and resets its backoff.
  Future<void> reconnect() {
    _cancelAutoRetry();
    _autoRetryAttempts = 0;
    return _reconnectInner();
  }

  Future<void>? _reconnectInFlight;

  /// Single-flight reconnect: concurrent manual/auto retries used
  /// to run duplicate attach+refresh sequences against the same
  /// socket. Everyone shares the in-flight attempt.
  Future<void> _reconnectInner() {
    final inFlight = _reconnectInFlight;
    if (inFlight != null) return inFlight;
    final f = _reconnectInnerImpl();
    _reconnectInFlight = f;
    return f.whenComplete(() {
      if (identical(_reconnectInFlight, f)) _reconnectInFlight = null;
    });
  }

  Future<void> _reconnectInnerImpl() => _guarded(() async {
        if (_disposed || quitInProgress) return;
        final sock = _socketPath;
        if (sock == null) {
          throw StateError('no backend address known');
        }
        if (client.isConnected) {
          var pingOk = false;
          try {
            await client.call('ping');
            pingOk = true;
          } catch (_) {
            await client.close();
          }
          if (_disposed || quitInProgress) return;
          if (pingOk) {
            return _refreshAfterReconnect();
          }
        }
        // The daemon itself may be gone (crash/kill): re-dialing the
        // stale socket can never succeed. Respawn via the launcher
        // first (desktop shell wires ensureBackend); tests/Android
        // leave it null and dial the known socket directly.
        final ensure = ensureBackend;
        if (ensure != null) {
          final ok = await ensure();
          if (_disposed || quitInProgress) return;
          if (!ok) throw StateError('backend unavailable');
        }
        await _ensureConnected(sock);
        if (_disposed || quitInProgress) {
          await client.close();
          return;
        }
        attachEvents();
        await _refreshAfterReconnect();
      });

  /// refreshAll swallows its own failures (it is guarded too): when it
  /// hit a transport error the backend must stay marked dead instead
  /// of the outer guard flipping it back alive on apparent success.
  Future<void> _refreshAfterReconnect() async {
    await refreshAll();
    // A failed initial launch never got to load preferences, logs or updates.
    await _loadDesktopSnapshot();
    if (!_backendAlive) {
      throw TimeoutException('ipc reconnect timed out');
    }
  }

  // --- loading ---

  Future<void>? _refreshAllInFlight;

  /// Single-flight full refresh (see refreshSubs): overlapping
  /// refreshAll calls (boot + events + user actions) used to race
  /// three large list fetches and apply them out of order.
  Future<void> refreshAll() {
    final inFlight = _refreshAllInFlight;
    if (inFlight != null) return inFlight;
    final f = _refreshAllImpl();
    _refreshAllInFlight = f;
    return f.whenComplete(() {
      if (identical(_refreshAllInFlight, f)) _refreshAllInFlight = null;
    });
  }

  Future<void> _refreshAllImpl() => _guarded(() async {
        final revision = _sudoRevision;
        final stateRevision = _stateRevision;
        final selectionRevision = _selectionRevision;
        final savedSettings = settings;
        final rawState = await client.call('state.get');
        final state = rawState is Map
            ? Map<String, dynamic>.from(rawState)
            : <String, dynamic>{};
        final prevState = connectionState;
        protectedRecords = state['protectedRecords'] == true;
        if (!_sudoBusy && revision == _sudoRevision) {
          sudoEnabled = state['sudoEnabled'] == true;
          sudoStored = state['sudoStored'] == true;
        }
        if (stateRevision == _stateRevision) {
          connectionState = state['state'] as String? ?? connectionState;
          _killSwitchActive = state['killSwitchActive'] == true;
          // Stale active id: the daemon reports its last server even
          // while disconnected; mirroring it kept a ghost "active"
          // server (and toggle fallbacks connected to it) forever.
          if (ConnectionStates.hasSession(connectionState)) {
            final id = state['server'] as String? ?? activeServerId;
            if (ConnectionStates.isConnected(connectionState) &&
                (prevState != connectionState || activeServerId != id)) {
              insights.rememberServer(id);
            }
            activeServerId = id;
          } else if (!ConnectionStates.isBusy(connectionState)) {
            activeServerId = '';
          }
        }
        // The daemon reports the manual selection separately from the
        // connected server. A legacy literal 'auto' (or a vanished
        // selection the daemon cleared) heals to "none selected".
        if (selectionRevision == _selectionRevision &&
            state.containsKey('selectedServer')) {
          selectedServerId = state['selectedServer'] as String? ?? '';
          if (selectedServerId == 'auto') selectedServerId = '';
        }
        final ft = state['foreignTun'];
        if (ft is List) {
          foreignTun = [for (final e in ft) e.toString()];
        }
        if (identical(savedSettings, settings) && state['settings'] is Map) {
          settings = AppSettings.fromJson(
              Map<String, dynamic>.from(state['settings'] as Map));
        }
        if (stateRevision == _stateRevision) _trackAppliedRouting(prevState);
        final serversRevision = _serversRevision;
        final list = await client.call('servers.list');
        if (serversRevision == _serversRevision && list is List) {
          servers = [
            for (final e in list)
              Server.fromJson(Map<String, dynamic>.from(e as Map))
          ];
        }
        final subs = await client.call('subscriptions.list');
        if (subs is List) {
          _acceptSubscriptions(subs, snapshot: true);
          _checkAlerts();
        }
        notifyListeners();
      }, clearError: false);

  Future<void> loadUiState() async {
    try {
      final raw = await client.call('ui.get');
      if (raw is Map) {
        final m = Map<String, dynamic>.from(raw);
        final exp = m['expandedSubs'];
        if (exp is Map) {
          for (final k in exp.keys) {
            subscriptionExpanded[k as String] = exp[k] == true;
          }
        }
        if (m['notifications'] is bool) {
          notificationsEnabled = m['notifications'] as bool;
        }
        notifyListeners();
      }
    } catch (_) {}
  }

  void persistUi() {
    _uiSaveDebounce?.cancel();
    _uiSaveDebounce = Timer(const Duration(milliseconds: 500), () async {
      try {
        await client.call('ui.update', {
          'expandedSubs': Map<String, bool>.from(subscriptionExpanded),
          'notifications': notificationsEnabled,
        });
      } catch (_) {}
    });
  }

  Future<void> setNotifications(bool v) async {
    notificationsEnabled = v;
    notifyListeners();
    persistUi();
    if (v) {
      // Enabling is the moment to ask (Android 13+ runtime
      // permission was never requested anywhere before bug42).
      if (!Notifier.ready) await Notifier.init();
      await Notifier.requestPermission();
    }
  }

  Future<void> setLaunchOnLogin(bool v) async {
    // Reflect reality, not intent: flip state only after the OS
    // registration succeeded, otherwise the toggle lies (previously
    // it flipped first and swallowed every failure).
    try {
      if (v) {
        await LaunchAtStartup.instance.enable();
      } else {
        await LaunchAtStartup.instance.disable();
      }
      launchOnLogin = v;
    } catch (e) {
      lastError = friendlyError(e);
    }
    notifyListeners();
  }

  Future<void> refreshLoginState() async {
    try {
      launchOnLogin = await LaunchAtStartup.instance.isEnabled();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _notify(String title, String body) async {
    if (!notificationsEnabled) return;
    await Notifier.show(title, body);
  }

  // --- connection ---

  // A burst of server taps has one destination, not a queue of tunnels.
  // A null target is a stop, including during selection or a rebuild.
  Completer<void>? _connectionWork;
  String? _target;
  bool _pinTarget = false, _dialing = false;
  Future<String?>? _interrupt;
  bool get connectionActionPending => _connectionWork != null;

  Future<void> toggleConnection() {
    final stop = connectionActionPending ||
        ConnectionStates.isConnected(connectionState) ||
        ConnectionStates.isBusy(connectionState);
    return _requestConnection(stop ? null : selectedServerIdOrActive);
  }

  Future<void> _requestConnection(String? id, {bool pin = false}) {
    final pending = _connectionWork;
    if (pending != null && id == _target) return pending.future;
    _target = id;
    _pinTarget = pin;
    if (pending != null) {
      // Interrupt verification immediately. Wait for BOTH replies before
      // starting another core, even if disconnect happens to return first.
      if (_dialing) _interrupt ??= _stopSession();
      return pending.future;
    }
    final work = _connectionWork = Completer<void>();
    unawaited(_driveConnection(work));
    notifyListeners();
    return work.future;
  }

  Future<String?> _stopSession() => _guardedResult(() async {
        await client.call('connection.disconnect');
      });

  Future<void> _driveConnection(Completer<void> work) async {
    var needsStop = ConnectionStates.isConnected(connectionState) ||
        ConnectionStates.isBusy(connectionState);
    try {
      while (!_disposed && !quitInProgress) {
        final id = _target;
        if (id != null && _pinTarget) {
          final ok = await selectServer(id);
          if (id != _target) continue;
          if (!ok || selectedServerId != id || _disposed || quitInProgress) {
            return;
          }
          _pinTarget = false;
        }
        if (needsStop) {
          if (await _stopSession() != null) return;
          needsStop = false;
          continue;
        }
        if (id == null) return;
        _dialing = true;
        Object? reply;
        await _guarded(() async {
          if (id.isEmpty) {
            throw Exception('no server selected: pick a server first');
          }
          try {
            reply = await client.call('connection.connect', {'serverId': id});
          } catch (e) {
            // Mobile reports the interrupted verification as a cancelled RPC.
            if (_interrupt == null || _isTransportError(e)) rethrow;
          }
        }, connecting: true);
        _dialing = false;
        final stop = _interrupt;
        if (stop == null) return;
        if (await stop != null) return;
        _interrupt = null;
        // Desktop handlers run concurrently. If Stop beat Connect into the
        // daemon, a late successful start must also be torn down.
        final result = reply;
        needsStop =
            result is Map && result['state'] == ConnectionStates.connected;
      }
    } finally {
      _dialing = false;
      _interrupt = null;
      _connectionWork = null;
      work.complete();
      _scheduleTests();
      if (!_disposed && sudoEnabled && !_sudoBusy) {
        unawaited(_refreshSudoStatus());
      }
      notifyListeners();
    }
  }

  /// Mirror a failed connect into the Logs tab and re-sync state
  /// from the backend. Message text is the already-redacted
  /// user-facing summary; share links and payloads never enter this
  /// path. The previous version FORCED "disconnected" locally —
  /// inventing state the backend may not share (a connect can fail
  /// while an earlier tunnel is still up). refreshAll (now
  /// single-flight) re-reads the truth instead.
  void _logConnectFailure(String message) {
    logs = [
      ...logs,
      LogEntry(
        at: DateTime.now(),
        level: 3,
        message: 'connect failed: $message',
      ),
    ];
    unawaited(refreshAll());
  }

  /// Surface a non-IPC connect failure (for example Android VPN setup) in
  /// the same inline error and Logs pipeline as a backend rejection.
  void reportConnectFailure(String message) {
    _logConnectFailure(message);
    lastError = message;
    notifyListeners();
  }

  /// Server id a manual Connect press would send ('' = nothing
  /// picked yet; callers must surface that instead of connecting).
  String get selectedServerIdOrActive =>
      selectedServerId.isNotEmpty ? selectedServerId : activeServerId;

  Future<void> connectToServer(String id) => _requestConnection(id, pin: true);

  Future<void> reconnectToApply() async {
    if (connectionActionPending ||
        !ConnectionStates.hasSession(connectionState)) {
      return;
    }
    await _requestConnection(selectedServerIdOrActive);
  }

  /// Select a server; true only when the backend accepted the
  /// selection. Callers that go on to connect must check this —
  /// the old void/_guarded version swallowed select failures and
  /// connectToServer then connected the previously selected server.
  Future<bool> selectServer(String id) {
    final previous = _selectionWrite;
    final write = _selectionWrite = previous == null
        ? _selectServer(id)
        : previous.then((_) => _selectServer(id));
    return write.whenComplete(() {
      if (_selectionWrite == write) _selectionWrite = null;
    });
  }

  Future<bool>? _selectionWrite;

  Future<bool> _selectServer(String id) async {
    if (_disposed || quitInProgress) return false;
    // AUTO is removed: 'auto'/'' never select anything here.
    if (id.isEmpty || id == 'auto') {
      lastError = 'Select a specific server — there is no AUTO mode.';
      notifyListeners();
      return false;
    }
    final err = await _guardedResult(() async {
      final out = await client.call('servers.select', {'serverId': id});
      _selectionRevision++;
      // The daemon echoes {serverId}; stay optimistic on unexpected
      // payloads, but never resurrect an auto flag from old daemons.
      if (out is Map) {
        final m = Map<String, dynamic>.from(out);
        final sid = m['serverId'];
        selectedServerId = sid is String && sid != 'auto' ? sid : id;
      } else {
        selectedServerId = id;
      }
      notifyListeners();
    });
    return err == null;
  }

  Future<void> testServers([List<String>? ids]) => _startTests(ids, false);

  Future<void> testDownload([List<String>? ids]) => _startTests(ids, true);

  void _finishTests() {
    _testRun = null;
    _sentTest = null;
    testingServers.clear();
    testingDownload = false;
    _scheduleTests();
    notifyListeners();
  }

  Future<void> cancelTests() async {
    if (_testRun == null) return;
    final run = _sentTest;
    final starting = _startingTest;
    _finishTests();
    if (run != null) await _cancelSent(run, starting);
  }

  Future<void> _cancelSent(String run, Future<void>? starting) async {
    final sequence = _testSequence;
    // Don't let Stop reach a concurrent daemon handler before Start.
    // The next test can start as soon as that same Start is acknowledged.
    if (starting != null) await starting;
    if (_disposed || quitInProgress || !client.isConnected) return;
    await _guardedResult(() async {
      await client.call('servers.cancelTest', {'runId': run});
    }, current: () => _testRun == null && sequence == _testSequence);
  }

  Future<void> testServices(
          List<String> ids, List<Map<String, String>> checks) =>
      _startTests(ids, false, checks: checks);

  Future<void> _startTests(List<String>? ids, bool download,
      {List<Map<String, String>>? checks}) async {
    if (download &&
        (insights.group('profiles')[network]?['blockDownload'] == true ||
            (insights.flag('wifiTests') &&
                !['wifi', 'ethernet'].contains(network)))) {
      lastError = 'Download tests are disabled on this network.';
      notifyListeners();
      return;
    }
    final info = {
      for (final s in servers)
        if (s.isInfoEntry) s.id,
    };
    final targets = (ids ?? servers.map((s) => s.id))
        .where((id) => !info.contains(id))
        .toList();
    if (targets.isEmpty) return;
    // A queued replacement might be cancelled or rejected before it reaches
    // the backend. Retire the actual in-flight request even in that case.
    final sent = _sentTest;
    _sentTest = null;
    if (sent != null) unawaited(_cancelSent(sent, _startingTest));
    final run = '${DateTime.now().microsecondsSinceEpoch}-${++_testSequence}';
    _testRun = run;
    if (checks != null) {
      _serviceRun = run;
      _serviceStartError = null;
      serviceResults.clear();
    }
    testingDownload = download;
    testingServers
      ..clear()
      ..addAll(targets);
    final previous = _startingTest;
    final started = Completer<void>();
    _startingTest = started.future;
    notifyListeners();
    try {
      if (previous != null) await previous;
      if (run != _testRun || _disposed || quitInProgress) return;
      final err = await _guardedResult(() async {
        _sentTest = run;
        await client.call('servers.test', {
          'serverIds': targets,
          'runId': run,
          'mode': checks != null
              ? 'services'
              : download
                  ? 'download'
                  : 'delay',
          if (checks != null) 'checks': checks,
          if (network == 'mobile') 'cellular': true,
        });
      }, current: () => run == _testRun);
      if (err != null && run == _serviceRun) _serviceStartError = err;
      if (err != null && run == _testRun) _finishTests();
    } finally {
      if (_startingTest == started.future) _startingTest = null;
      started.complete();
    }
  }

  // --- subscriptions ---

  Future<void> addSubscription(String name, String url) async {
    await tryAddSubscription(name, url);
  }

  /// Like [addSubscription], but reports the outcome to the caller so an
  /// interactive dialog can stay open and show the failure in place.
  /// Returns null on success, otherwise a user-facing error message.
  Future<String?> tryAddSubscription(String name, String url,
          {String userAgent = '',
          int updateIntervalMin = 0,
          bool enabled = true}) =>
      _guardedResult(() async {
        await client.call('subscriptions.add', {
          'name': name,
          'url': url,
          if (userAgent.isNotEmpty) 'userAgent': userAgent,
          if (updateIntervalMin != 0) 'updateIntervalMin': updateIntervalMin,
          if (!enabled) 'enabled': false
        });
        // The daemon fetches the new subscription before replying;
        // pull both lists so the freshly fetched servers show up
        // without waiting for a manual refresh.
        await refreshSubs();
        await refreshServers();
      });

  Future<void> editSubscription(String id,
      {String? name,
      String? url,
      bool? enabled,
      int? updateIntervalMin}) async {
    await tryEditSubscription(id,
        name: name,
        url: url,
        enabled: enabled,
        updateIntervalMin: updateIntervalMin);
  }

  /// Edit counterpart of [tryAddSubscription]: same IPC, but returns an
  /// error message (null on success) instead of only surfacing it via
  /// [lastError].
  Future<String?> tryEditSubscription(String id,
          {String? name,
          String? url,
          bool? enabled,
          int? updateIntervalMin,
          String? userAgent}) =>
      _guardedResult(() async {
        final payload = <String, dynamic>{'id': id};
        if (name != null) payload['name'] = name;
        if (url != null) payload['url'] = url;
        if (enabled != null) payload['enabled'] = enabled;
        if (userAgent != null) payload['userAgent'] = userAgent;
        if (updateIntervalMin != null) {
          payload['updateIntervalMin'] = updateIntervalMin;
        }
        await client.call('subscriptions.edit', payload);
        await refreshSubs();
        await refreshServers();
      });

  Future<void> removeSubscription(String id) => _guarded(() async {
        await client.call('subscriptions.remove', {'id': id});
        await refreshAll();
      });

  Future<void> updateSubscriptions([String? id]) => _guarded(() async {
        // Mark only OUR keys: clear() in finally used to kill the
        // spinner of a concurrent refresh that had set its own keys.
        final mine = <String>{
          if (id != null) id,
          if (id == null)
            for (final s in subscriptions) s.id,
        };
        for (final k in mine) {
          updatingSubs[k] = true;
        }
        notifyListeners();
        var ok = 0;
        try {
          final out =
              await client.call('subscriptions.update', {'id': id ?? ''});
          if (out is Map) {
            ok = (out['updated'] as num?)?.toInt() ?? 0;
          }
        } finally {
          for (final k in mine) {
            updatingSubs.remove(k);
          }
          notifyListeners();
        }
        await refreshAll();
        if (ok > 0) {
          _notify('Connective: subscriptions updated',
              '$ok subscription${ok == 1 ? '' : 's'} refreshed.');
        }
      });

  Future<void>? _subsRefreshInFlight;

  /// Single-flight subscriptions refresh (mirrors _reconnectInner):
  /// concurrent callers share one fetch instead of racing stale
  /// lists over each other.
  Future<void> refreshSubs() {
    final inFlight = _subsRefreshInFlight;
    if (inFlight != null) return inFlight;
    final f = _refreshSubsImpl();
    _subsRefreshInFlight = f;
    return f.whenComplete(() {
      if (identical(_subsRefreshInFlight, f)) _subsRefreshInFlight = null;
    });
  }

  Future<void> _refreshSubsImpl() async {
    try {
      final subs = await client.call('subscriptions.list');
      if (subs is List) {
        _acceptSubscriptions(subs);
        notifyListeners();
      }
    } catch (e) {
      lastError = friendlyError(e);
      notifyListeners();
    }
  }

  // --- servers ---

  Future<ServerImport?> importServers(String text) async {
    ServerImport? result;
    await _guarded(() async {
      final response = await client.call('servers.import', {'text': text});
      result = (
        added: response['added'] as int,
        duplicates: response['duplicates'] as int,
        invalid: response['invalid'] as int,
      );
      if (result!.added > 0) await refreshServers();
    });
    return result;
  }

  Future<void> importServer(String link) => _guarded(() async {
        await client.call('servers.add', {'link': link});
        await refreshServers();
      });

  Future<void> saveServer(Server s) => _guarded(() async {
        if (s.id.isEmpty) {
          await client.call('servers.add', {'server': s.toJson()});
        } else {
          await client.call('servers.update', {'server': s.toJson()});
        }
        await refreshServers();
      });

  Future<void> removeServer(String id) => _guarded(() async {
        await client.call('servers.remove', {'id': id});
        await refreshServers();
      });

  Future<void> duplicateServer(String id) => _guarded(() async {
        await client.call('servers.duplicate', {'id': id});
        await refreshServers();
      });

  Future<String?> exportServer(String id) async {
    try {
      final out = await client.call('servers.export', {'id': id});
      if (out is Map) return out['link'] as String?;
      return null;
    } catch (e) {
      lastError = friendlyError(e);
      notifyListeners();
      return null;
    }
  }

  Future<void>? _serversRefreshInFlight;

  /// Single-flight servers refresh (see refreshSubs).
  Future<void> refreshServers() {
    final inFlight = _serversRefreshInFlight;
    if (inFlight != null) return inFlight;
    final f = _refreshServersImpl();
    _serversRefreshInFlight = f;
    return f.whenComplete(() {
      if (identical(_serversRefreshInFlight, f)) _serversRefreshInFlight = null;
    });
  }

  Future<void> _refreshServersImpl() async {
    try {
      final list = await client.call('servers.list');
      if (list is List) {
        servers = [
          for (final e in list)
            Server.fromJson(Map<String, dynamic>.from(e as Map))
        ];
        notifyListeners();
      }
    } catch (e) {
      lastError = friendlyError(e);
      notifyListeners();
    }
  }

  // --- updates ---

  void applyUpdateStatus(Map<String, dynamic> m) {
    updateState = m['state'] as String? ?? updateState;
    final info = m['info'];
    updateInfo = info is Map
        ? UpdateInfo.fromJson(Map<String, dynamic>.from(info))
        : null;
    final prog = m['progress'];
    updateProgress = prog is Map
        ? UpdateProgress.fromJson(Map<String, dynamic>.from(prog))
        : const UpdateProgress();
    final err = m['error'] as String?;
    updateError = (err == null || err.isEmpty) ? null : err;
    updateChannel = m['channel'] as String? ?? updateChannel;
    updateCurrent = m['currentVersion'] as String? ?? updateCurrent;
    updateLastCheck = (m['lastCheckUnix'] as num?)?.toInt() ?? updateLastCheck;
    updateStaged = m['staged'] as bool? ?? false;
    notifyListeners();
  }

  Future<void> refreshUpdateStatus() async {
    try {
      final out = await client.call('update.status');
      if (out is Map) {
        applyUpdateStatus(Map<String, dynamic>.from(out));
      }
    } catch (e) {
      // Offline or old backend: updates stay quiet, never block the UI.
    }
  }

  Future<void> checkForUpdates() => _guarded(() async {
        final out = await client.call('update.check');
        if (out is Map) {
          applyUpdateStatus(Map<String, dynamic>.from(out));
        }
      });

  Future<void> downloadUpdate() => _guarded(() async {
        final out = await client.call('update.download');
        if (out is Map) {
          applyUpdateStatus(Map<String, dynamic>.from(out));
        }
      });

  Future<void> cancelUpdate() => _guarded(() async {
        final out = await client.call('update.cancel');
        if (out is Map) {
          applyUpdateStatus(Map<String, dynamic>.from(out));
        }
      });

  Future<void> installUpdate() => _guarded(() async {
        final out = await client.call('update.install');
        if (out is Map) {
          applyUpdateStatus(Map<String, dynamic>.from(out));
        }
      });

  /// Retry a failed/cancelled/rolled-back update. A fresh check is the
  /// only legal transition out of those states (backend state.go); when
  /// it confirms an update, download immediately so a single press
  /// resumes the whole flow.
  Future<void> retryUpdate() => _guarded(() async {
        final checked = await client.call('update.check');
        if (checked is Map) {
          applyUpdateStatus(Map<String, dynamic>.from(checked));
        }
        // The handler answers "checking" and the verdict arrives on
        // event.update — wait for it (bounded) so one press really
        // resumes the download instead of stopping at a re-check.
        for (var i = 0; i < 40 && updateState == UpdateStates.checking; i++) {
          await Future.delayed(const Duration(milliseconds: 250));
          await refreshUpdateStatus();
        }
        if (updateState == UpdateStates.available) {
          final dl = await client.call('update.download');
          if (dl is Map) {
            applyUpdateStatus(Map<String, dynamic>.from(dl));
          }
        }
      });

  Future<void> dismissUpdate() => _guarded(() async {
        final out = await client.call('update.dismiss');
        if (out is Map) {
          applyUpdateStatus(Map<String, dynamic>.from(out));
        } else {
          updateState = UpdateStates.idle;
          updateInfo = null;
          updateStaged = false;
          notifyListeners();
        }
      });

  String updateLastCheckLabel() {
    if (updateLastCheck <= 0) return 'Never';
    final at = DateTime.fromMillisecondsSinceEpoch(updateLastCheck * 1000);
    final now = DateTime.now();
    final diff = now.difference(at);
    if (diff.inMinutes < 1) return 'Just now';
    if (diff.inHours < 1) return '${diff.inMinutes}m ago';
    if (diff.inDays < 1) return '${diff.inHours}h ago';
    return '${at.day.toString().padLeft(2, '0')}.${at.month.toString().padLeft(2, '0')}.${at.year}';
  }

  // --- settings ---

  /// Serialized settings writes. Concurrent full-document writes
  /// built from the same base snapshot used to lose updates (the
  /// second toggle overwrote the first); writes now queue, and
  /// updateSettings REBASES the caller's intended diff (vs the
  /// snapshot captured at call time) onto the latest settings when
  /// its turn comes.
  Future<void> _settingsWriteChain = Future.value();

  Future<void> _enqueueSettingsWrite(Future<void> Function() op) {
    final run = _settingsWriteChain.then((_) => op());
    _settingsWriteChain = run.catchError((_) {});
    return run;
  }

  AppSettings _rebaseOnto(AppSettings base, AppSettings next, AppSettings cur) {
    final baseJ = base.toJson();
    final nextJ = next.toJson();
    final merged = cur.toJson();
    nextJ.forEach((key, value) {
      if (jsonEncode(value) != jsonEncode(baseJ[key])) {
        merged[key] = value;
      }
    });
    return AppSettings.fromJson(merged);
  }

  Future<void> updateSettings(AppSettings next) {
    final base = settings;
    return _changeSettings(() => _rebaseOnto(base, next, settings));
  }

  // Apply a single row to the last successful write. Two rapid removals
  // must not recreate each other's entries from a stale copy of the map.
  Future<void> setAppServer(String app, String? serverId) =>
      _changeSettings(() {
        final routes = {...settings.appRoutes};
        if (serverId == null) {
          routes.remove(app);
        } else {
          routes[app] = serverId;
        }
        return settings.copyWith(appRoutes: routes);
      });

  Future<void> _changeSettings(AppSettings Function() change) =>
      _enqueueSettingsWrite(() => _guarded(() async {
            final out = await client.call('settings.update', change().toJson());
            if (out is Map) {
              settings = AppSettings.fromJson(Map<String, dynamic>.from(out));
              notifyListeners();
            }
          }));

  // --- split tunnel (per-app routing; backend-owned settings) ---
  List<RunningApp> runningApps = const [];
  bool runningAppsLoading = false;

  /// Refresh the running-process inventory (read-only daemon probe).
  /// Quiet on failure: manual entry always stays available.
  Future<void> refreshRunningApps() async {
    runningAppsLoading = true;
    notifyListeners();
    try {
      final out = await client.call('apps.list');
      if (out is List) {
        runningApps = [
          for (final e in out)
            if (e is Map) RunningApp.fromJson(Map<String, dynamic>.from(e))
        ];
        notifyListeners();
      }
    } catch (_) {
    } finally {
      runningAppsLoading = false;
      notifyListeners();
    }
  }

  /// Merged picker rows: running apps first (most instances, then
  /// name), then configured-but-not-running apps alphabetically.
  List<SplitAppRow> splitAppRows() {
    final configured = settings.splitApps
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    final byId = <String, RunningApp>{};
    for (final a in runningApps) {
      if (a.id.isNotEmpty) byId[a.id] = a;
    }
    final rows = <SplitAppRow>[];
    final sortedRunning = [...byId.values]..sort((a, b) {
        if (a.count != b.count) return b.count.compareTo(a.count);
        return a.displayName
            .toLowerCase()
            .compareTo(b.displayName.toLowerCase());
      });
    for (final a in sortedRunning) {
      rows.add(SplitAppRow(
        id: a.id,
        name: a.displayName,
        running: true,
        count: a.count,
        selected: configured.contains(a.id),
      ));
    }
    final rest = configured.difference(byId.keys.toSet()).toList()..sort();
    for (final id in rest) {
      rows.add(SplitAppRow(
        id: id,
        name: id,
        running: false,
        count: 0,
        selected: true,
      ));
    }
    return rows;
  }

  /// "Only" mode chosen while no apps are picked yet: the mode is
  /// HELD locally and sent atomically with the first picked app.
  /// Sending only+empty first made the backend downgrade it to off,
  /// so the user's first pick (sent with mode=off) never stuck.
  bool _pendingSplitOnly = false;

  /// Drop a held split-only intent (picker closed with no pick).
  void clearPendingSplitOnly() {
    _pendingSplitOnly = false;
  }

  Future<void> setSplitMode(String mode) {
    if (mode == 'only' && settings.splitApps.isEmpty) {
      _pendingSplitOnly = true;
      return Future<void>.value();
    }
    _pendingSplitOnly = false;
    return _enqueueSettingsWrite(() => _guarded(() async {
          final out = await client.call(
              'settings.update', settings.copyWith(splitMode: mode).toJson());
          if (out is Map) {
            settings = AppSettings.fromJson(Map<String, dynamic>.from(out));
            notifyListeners();
          }
        }));
  }

  Future<void> setSplitAppSelected(String id, bool selected) =>
      _enqueueSettingsWrite(() => _guarded(() async {
            // Match the server's NormalizeAppID/NormalizePackageName
            // lowercasing so manual adds dedupe against stored ids.
            final trimmed = id.trim().toLowerCase();
            final cur = settings.splitApps.toSet();
            if (selected) {
              if (!cur.contains(trimmed) && cur.length >= kMaxSplitApps) {
                // Client-side cap: refuse before the backend rejects the
                // whole document, so the list state stays consistent.
                lastError = 'Split tunnel list is full ($kMaxSplitApps apps). '
                    'Remove one first.';
                notifyListeners();
                return;
              }
              cur.add(trimmed);
            } else {
              cur.remove(trimmed);
            }
            final next = cur.where((e) => e.trim().isNotEmpty).toList();
            // Atomic mode+apps send: a held "only" intent fires with the
            // first pick; removing the last app in only mode downgrades
            // to off in the same update (only+empty is rejected by the
            // backend and meaningless to the core).
            var effectiveMode = settings.splitMode;
            if (_pendingSplitOnly && next.isNotEmpty) {
              effectiveMode = 'only';
            }
            if (effectiveMode == 'only' && next.isEmpty) {
              effectiveMode = 'off';
            }
            final out = await client.call(
                'settings.update',
                settings
                    .copyWith(splitMode: effectiveMode, splitApps: next)
                    .toJson());
            if (out is Map) {
              settings = AppSettings.fromJson(Map<String, dynamic>.from(out));
              if (effectiveMode == 'only') _pendingSplitOnly = false;
              notifyListeners();
            }
          }));

  Future<void> addSplitApp(String id) => setSplitAppSelected(id.trim(), true);

  Future<void> removeSplitApp(String id) => setSplitAppSelected(id, false);

  // --- logs ---

  Future<void> refreshLogs() async {
    try {
      // Pull the whole retained ring (default would be only the newest
      // 200): the boot-time snapshot otherwise holds whatever existed
      // at startup — typically just the "listening" line — forever.
      final out = await client.call('logs.get', {'n': 2000, 'level': 0});
      if (out is List) {
        logs = [
          for (final e in out)
            LogEntry.fromJson(Map<String, dynamic>.from(e as Map))
        ];
        notifyListeners();
      }
    } catch (e) {
      lastError = friendlyError(e);
      notifyListeners();
    }
  }

  Future<void> clearLogs() => _guarded(() async {
        await client.call('logs.clear');
        logs = const [];
        notifyListeners();
      });

  List<LogEntry> get visibleLogs =>
      logs.where((e) => e.level >= logMinLevel).toList();

  @override
  void dispose() {
    _networkDelay?.cancel();
    _networkEvents?.cancel();
    _reminders?.cancel();
    _testDelay?.cancel();
    _maintenance?.cancel();
    _subscriptionTimer?.cancel();
    insights.dispose();
    _disposed = true;
    _cancelAutoRetry();
    _events?.cancel();
    _uiSaveDebounce?.cancel();
    client.dispose();
    super.dispose();
  }
}
