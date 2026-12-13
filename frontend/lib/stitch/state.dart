import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// VPN robot visual states from initVpnRobot STATES table.
enum RobotMode { disconnected, connecting, connected }

/// One server row as the dashboard renders it. The live adapter fills
/// these from the daemon's server list; the demo page uses its own
/// private mock type when [ConnectiveState.liveServers] is null.
class StitchServerRow {
  final String id;
  final String name;
  final int ms; // -1 = never tested
  final String flag; // ISO-2 code, '' = unknown
  final bool offline;
  final bool fav;
  final String protocolLine;
  final String downloadLabel;

  /// Owning subscription id ('' = manually added server). The
  /// dashboard groups rows into collapsible per-subscription
  /// sections by this.
  final String subscriptionId;
  const StitchServerRow({
    required this.id,
    required this.name,
    required this.ms,
    required this.flag,
    required this.offline,
    required this.fav,
    required this.protocolLine,
    this.downloadLabel = '',
    this.subscriptionId = '',
  });
  String get msText => offline || ms < 0 ? '---' : '$ms ms';
}

/// Subscription summary for the dashboard card / settings profile row.
class StitchSubInfo {
  /// Backend subscription id ('' in demo). Sections/buttons key on it.
  final String subId;
  final String name;
  final String detail; // e.g. '18 servers · Expires Jan 9, 2027'
  final String usedText; // e.g. '13 GB / 21 GB used'
  final String percentText; // e.g. '62%'
  final double fraction; // 0..1 quota bar width (0 when unlimited)
  final String badgeLetter;
  const StitchSubInfo({
    this.subId = '',
    required this.name,
    required this.detail,
    required this.usedText,
    required this.percentText,
    required this.fraction,
    required this.badgeLetter,
  });
}

/// One log row (time HH:mm:ss, level ERROR/WARN/INFO/TRACE).
class StitchLogRow {
  final String time;
  final String level;
  final String message;
  const StitchLogRow(this.time, this.level, this.message);
  String get searchText => '$time $level $message';
}

/// One split-tunnel app row.
class StitchAppRow {
  final String id;
  final String name;
  final int count;
  final bool checked;
  const StitchAppRow({
    required this.id,
    required this.name,
    required this.count,
    required this.checked,
  });
}

/// Shared connection state. Demo defaults are the exact initial values
/// in code1.html's script: isConnected=true,
/// activeNode='Netherlands-2', activeMs='97 ms', tunOn=true.
///
/// The live desktop app subclasses this (StitchLiveState) and overrides
/// the getters to proxy the real AppStore; the generated pages then run
/// unchanged against live data. Callbacks below are the wiring seam:
/// null = demo behavior, set = live behavior.
class ConnectiveState extends ChangeNotifier {
  bool _isConnected = true;
  bool _tunOn = true;
  String _activeNode = 'Netherlands-2';
  String _activeMs = '97 ms';
  String _activeFlag = 'nl';
  RobotMode _robotMode = RobotMode.connected;
  bool _toggling = false;

  bool get isConnected => _isConnected;
  set isConnected(bool v) => _isConnected = v;
  bool get tunOn => _tunOn;
  set tunOn(bool v) => _tunOn = v;
  String get activeNode => _activeNode;
  set activeNode(String v) => _activeNode = v;

  /// Stable id of the headline/active server ('' in demo mode where
  /// rows have no ids). Identity comparisons must prefer this over
  /// the display name (names collide and get renamed).
  String get activeServerId => '';
  String get activeMs => _activeMs;
  set activeMs(String v) => _activeMs = v;
  String get activeFlag => _activeFlag;
  set activeFlag(String v) => _activeFlag = v;
  RobotMode get robotMode => _robotMode;
  set robotMode(RobotMode v) => _robotMode = v;
  bool get toggling => _toggling;
  set toggling(bool v) => _toggling = v;

  /// Bento reactions forwarded to the robot springs
  /// (window CustomEvent 'bento:drag' in the HTML).
  final ValueNotifier<String?> bentoEvent = ValueNotifier<String?>(null);

  void reactToBento(String kind) => bentoEvent.value = kind;

  /// Public notify for page-level code (ChangeNotifier guards the member).
  void poke() => notifyListeners();

  setRobotMode(RobotMode m) {
    robotMode = m;
    notifyListeners();
  }

  void toggleTun() {
    final cb = onTunChanged;
    if (cb != null) {
      cb(!tunOn);
      return;
    }
    tunOn = !tunOn;
    notifyListeners();
  }

  void setTun(bool v) {
    final cb = onTunChanged;
    if (cb != null) {
      cb(v);
      return;
    }
    tunOn = v;
    notifyListeners();
  }

  void switchToNode(String name, String ms, String flag) {
    activeNode = name;
    activeMs = ms;
    activeFlag = flag;
    isConnected = true;
    robotMode = RobotMode.connected;
    notifyListeners();
  }

  // ---------------------------------------------------------------------------
  // Live-data surface (null/demo defaults; StitchLiveState overrides).
  // ---------------------------------------------------------------------------

  /// True when backed by the real store (vs. standalone demo).
  bool get isLive => false;

  List<StitchServerRow>? get liveServers => null;
  StitchSubInfo? get liveSubscription => null;

  /// Every subscription (merged Servers panel sections). Null in
  /// demo, where the dashboard synthesizes one section.
  List<StitchSubInfo>? get liveSubscriptions => null;
  List<StitchLogRow>? get liveLogs => null;
  List<StitchAppRow>? get liveApps => null;
  String? get liveRoutingMode => null;
  String? get liveDnsMode => null; // normalized: 'proxy' | 'system'
  String? get liveSplitMode => null;
  bool? get liveTun => null;
  bool? get liveKillSwitch => null;
  bool? get liveAllowLan => null;
  bool? get liveNotifications => null;
  bool? get liveAutoSyncSubs => null;
  int? get liveMtu => null;
  int? get liveMixedPort => null;
  bool? get liveAutoConnect => null;
  String? get liveTestUrlText => null;
  String? get errorText => null;
  bool get busyDisconnecting => false;
  bool get backendAlive => true;
  bool get routingPendingReconnect => false;
  String get foreignTunText => '';
  String get activeProtocolLine => 'VLESS / REALITY';
  String get latencyBreakdownText => 'TCP: 42 ms · TLS: 55 ms';

  // Traffic stats (demo strings until live).
  String get statDownText => '65.5 KB/s';
  String get statUpText => '633.4 KB/s';
  String get sessionText => '1.82 GB';
  String get uptimeText => '1h 09m';
  List<double> get chartUpValues => const [];
  List<double> get chartDownValues => const [];
  List<String> get chartTimeLabels => const [];
  String get chartAxisTopText => '5.0 MB/s';
  String get chartAxisMidText => '2.5 MB/s';
  bool get testingServers => false;
  bool get testingDownload => false;
  bool isTestingServer(String id) => false;
  bool get syncingSubscription => false;

  // Updates (settings row).
  String get updateSubtitle => 'Connective Desktop v6.0.4 (latest)';
  String get updateButtonLabel => 'Check Now';
  bool get updateBusy => false;
  bool get updateAvailable => false;
  String? get updateCurrentVersion => null;
  String? get updateChannel => null;
  bool? get updateAutoCheck => null;

  // ---------------------------------------------------------------------------
  // Wiring callbacks (null = demo/local behavior).
  // ---------------------------------------------------------------------------

  void Function()? onToggleConnection;
  void Function(String serverId)? onServerConnect;
  void Function(String serverId)? onToggleFavorite;
  Future<void> Function(List<String> ids)? onDelayTest;
  Future<void> Function(List<String> ids)? onDownloadTest;
  Future<void> Function()? onCancelTests;
  void Function()? onSyncSubscription;

  /// Per-subscription actions for the merged Servers panel section
  /// headers (beside each sub name): refresh its servers, latency-
  /// test only its servers, delete it (with confirm). Null = demo.
  void Function(String subId)? onSubscriptionUpdate;
  void Function(BuildContext context, String subId)? onSubscriptionDelete;
  void Function(BuildContext context)? onAddSubscription;
  void Function(BuildContext context, Offset position)? onSubscriptionMenu;
  void Function(BuildContext context, Offset position, String serverId)?
      onServerMenu;
  void Function(String mode)? onRoutingModeChanged;
  void Function(String mode)? onDnsModeChanged; // 'proxy' | 'system'
  void Function(String mode)? onSplitModeChanged;
  void Function(bool v)? onTunChanged;
  void Function(bool v)? onKillSwitchChanged;
  void Function(bool v)? onAllowLanChanged;
  void Function(bool v)? onNotificationsChanged;
  void Function(bool v)? onAutoSyncSubsChanged;
  void Function(int v)? onMtuChanged;
  void Function(String id, bool selected)? onAppToggled;
  void Function(String id)? onAddApp;
  void Function()? onRefreshApps;
  void Function()? onRefreshLogs;
  void Function()? onClearLogs;
  void Function()? onFlushDns;
  void Function(BuildContext context)? onCopyLogs;
  void Function(bool v)? onAutoConnectChanged;
  void Function(int v)? onMixedPortChanged;
  void Function(BuildContext context)? onCheckForUpdates;
  void Function(BuildContext context)? onExportConfig;
  void Function(BuildContext context)? onResetDefaults;
  void Function(String channel)? onUpdateChannelChanged;
  void Function(bool v)? onUpdateAutoCheckChanged;

  /// Tray / autostart preferences owned by the desktop shell. Null =
  /// the settings page keeps its demo-local switch state.
  String get themeMode => 'system';
  ValueChanged<String>? onThemeChanged;
  bool? trayMode;
  void Function(bool v)? onTrayModeChanged;
  bool? launchOnLoginState;
  void Function(bool v)? onLaunchOnLoginChanged;

  /// Sidebar expanded (false = icon rail). Flipped only by the
  /// sidebar's own toggle button — never by hover. The desktop shell
  /// persists it (SharedPreferences) via the callback, mirroring
  /// [trayMode]; without a shell callback it is session state.
  bool sidebarExpanded = false;
  void Function(bool v)? onSidebarExpandedChanged;

  /// Dismiss the live error banner (store.dismissError).
  void Function()? onDismissError;
  void Function()? onReconnect;
  void Function()? onReconnectToApply;

  /// Builds the shared update sign (components/update_banner.dart)
  /// when live; null in demo. Mounted by ConnectivePageShell under
  /// the header on every tab; zero-footprint unless an update is
  /// available.
  Widget Function()? updateBannerBuilder;
}
