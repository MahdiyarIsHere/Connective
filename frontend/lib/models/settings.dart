/// Mirrors backend settings.MaxSplitApps: hard cap on the per-app
/// split-tunnel list (a hostile document must not bloat the core config).
const int kMaxSplitApps = 200;

/// Application settings mirror (backend/internal/settings JSON).
class AppSettings {
  // The Go engine embeds settings.Advanced in the top-level JSON object.
  // Keep a closed set of keys so older clients never echo unknown IPC data.
  static const advancedDefaults = <String, Object>{
    'disableRecovery': false,
    'reconnectOnDrop': false,
    'reconnectSec': 0,
    'retryLimit': 0,
    'failureThreshold': 0,
    'connectTimeoutSec': 0,
    'resumeAfterSleep': false,
    'testRetries': 0,
    'downloadMB': 0,
    'downloadUrl': '',
    'mobileTimeout': 0,
    'mobileWorkers': 0,
    'mobileDownloadMB': 0,
    'remoteDns': '',
    'localDns': '',
    'ipStrategy': '',
    'dnsCacheSec': 0,
    'stack': '',
    'autoMtu': false,
    'lanMode': '',
    'blockQuic': false,
    'subRoute': '',
    'keepDuplicates': false,
    'logLevel': '',
  };
  final Map<String, Object> advanced;
  Object option(String key) => advanced[key] ?? advancedDefaults[key]!;
  bool get reconnectOnDrop => option('reconnectOnDrop') == true;
  AppSettings patch(Map<String, dynamic> values) =>
      AppSettings.fromJson({...toJson(), ...values});

  /// Interface MTU bounds. Keep in sync with backend
  /// internal/settings.MinMTU / MaxMTU / DefaultMTU: the daemon rejects
  /// anything outside this range and the UI never persists it either.
  static const int mtuMin = 1280;
  static const int mtuMax = 9000;
  static const int mtuDefault = 1500;

  final bool autoConnect;

  /// 'global' | 'rules' | 'iran-direct' (Iran split-tunnel preset,
  /// docs/IRAN_DIRECT.md).
  final String routingMode;
  final String dnsMode;
  final bool tunEnabled;
  final bool killSwitch;
  final bool allowLan;
  final int mixedPort;
  final int testTimeoutMs;
  final bool updateOnStart;
  final String theme;
  final String logRetention;
  final String connectionTestUrl;
  final int clashApiPort;
  final String corePath;
  final String helperPath;
  final int mtu;
  final int testConcurrency;
  final int healthIntervalSec;
  final String updateChannel;
  final bool updateAutoCheck;
  final bool autoSyncSubs;
  final String splitMode;
  final List<String> splitApps;
  final List<String> domainRules;
  final bool perAppServers;
  final Map<String, String> appRoutes;

  const AppSettings({
    this.advanced = const {},
    this.autoConnect = false,
    this.routingMode = 'global',
    this.dnsMode = 'proxy-aware',
    this.tunEnabled = true,
    this.killSwitch = false,
    this.allowLan = false,
    this.mixedPort = 10808,
    this.testTimeoutMs = 5000,
    this.updateOnStart = true,
    this.theme = 'dark',
    this.logRetention = '',
    this.connectionTestUrl =
        'http://connectivitycheck.gstatic.com/generate_204',
    this.clashApiPort = 16756,
    this.corePath = '',
    this.helperPath = '',
    this.mtu = mtuDefault,
    this.testConcurrency = 5,
    this.healthIntervalSec = 30,
    this.updateChannel = 'stable',
    this.updateAutoCheck = true,
    this.autoSyncSubs = true,
    this.splitMode = 'off',
    this.splitApps = const [],
    this.domainRules = const [],
    this.perAppServers = false,
    this.appRoutes = const {},
  });

  AppSettings copyWith({
    Map<String, Object>? advanced,
    bool? autoConnect,
    String? routingMode,
    String? dnsMode,
    bool? tunEnabled,
    bool? killSwitch,
    bool? allowLan,
    int? mixedPort,
    int? testTimeoutMs,
    bool? updateOnStart,
    String? theme,
    String? logRetention,
    String? connectionTestUrl,
    int? clashApiPort,
    String? corePath,
    String? helperPath,
    int? mtu,
    int? testConcurrency,
    int? healthIntervalSec,
    String? updateChannel,
    bool? updateAutoCheck,
    bool? autoSyncSubs,
    String? splitMode,
    List<String>? splitApps,
    List<String>? domainRules,
    bool? perAppServers,
    Map<String, String>? appRoutes,
  }) =>
      AppSettings(
        advanced: advanced ?? this.advanced,
        autoConnect: autoConnect ?? this.autoConnect,
        routingMode: routingMode ?? this.routingMode,
        dnsMode: dnsMode ?? this.dnsMode,
        tunEnabled: tunEnabled ?? this.tunEnabled,
        killSwitch: killSwitch ?? this.killSwitch,
        allowLan: allowLan ?? this.allowLan,
        mixedPort: mixedPort ?? this.mixedPort,
        testTimeoutMs: testTimeoutMs ?? this.testTimeoutMs,
        updateOnStart: updateOnStart ?? this.updateOnStart,
        theme: theme ?? this.theme,
        logRetention: logRetention ?? this.logRetention,
        connectionTestUrl: connectionTestUrl ?? this.connectionTestUrl,
        clashApiPort: clashApiPort ?? this.clashApiPort,
        corePath: corePath ?? this.corePath,
        helperPath: helperPath ?? this.helperPath,
        mtu: mtu ?? this.mtu,
        testConcurrency: testConcurrency ?? this.testConcurrency,
        healthIntervalSec: healthIntervalSec ?? this.healthIntervalSec,
        updateChannel: updateChannel ?? this.updateChannel,
        updateAutoCheck: updateAutoCheck ?? this.updateAutoCheck,
        autoSyncSubs: autoSyncSubs ?? this.autoSyncSubs,
        splitMode: splitMode ?? this.splitMode,
        splitApps: splitApps ?? this.splitApps,
        domainRules: domainRules ?? this.domainRules,
        perAppServers: perAppServers ?? this.perAppServers,
        appRoutes: appRoutes ?? this.appRoutes,
      );

  factory AppSettings.fromJson(Map<String, dynamic> j) => AppSettings(
        advanced: Map.unmodifiable({
          for (final e in advancedDefaults.entries)
            if (j[e.key]?.runtimeType == e.value.runtimeType)
              e.key: j[e.key] as Object
        }),
        autoConnect: j['autoConnect'] as bool? ?? false,
        routingMode: j['routingMode'] as String? ?? 'global',
        dnsMode: j['dnsMode'] as String? ?? 'proxy-aware',
        tunEnabled: j['tunEnabled'] as bool? ?? true,
        killSwitch: j['killSwitch'] as bool? ?? false,
        allowLan: j['allowLan'] as bool? ?? false,
        mixedPort: (j['mixedPort'] as num?)?.toInt() ?? 10808,
        testTimeoutMs: (j['testTimeoutMs'] as num?)?.toInt() ?? 5000,
        updateOnStart: j['updateOnStart'] as bool? ?? true,
        theme: j['theme'] as String? ?? 'dark',
        logRetention: j['logRetention'] as String? ?? '',
        connectionTestUrl: j['connectionTestUrl'] as String? ??
            'http://connectivitycheck.gstatic.com/generate_204',
        clashApiPort: (j['clashApiPort'] as num?)?.toInt() ?? 16756,
        corePath: j['corePath'] as String? ?? '',
        helperPath: j['helperPath'] as String? ?? '',
        mtu: (j['mtu'] as num?)?.toInt() ?? mtuDefault,
        testConcurrency: (j['testConcurrency'] as num?)?.toInt() ?? 5,
        healthIntervalSec: (j['healthIntervalSec'] as num?)?.toInt() ?? 30,
        updateChannel: j['updateChannel'] as String? ?? 'stable',
        updateAutoCheck: j['updateAutoCheck'] as bool? ?? true,
        autoSyncSubs: j['autoSyncSubs'] as bool? ?? true,
        splitMode: j['splitMode'] as String? ?? 'off',
        domainRules: List<String>.from(j['domainRules'] as List? ?? []),
        perAppServers: j['perAppServers'] == true,
        appRoutes: Map.unmodifiable({
          for (final row in (j['appRoutes'] as List? ?? []).whereType<Map>())
            if (row['app'] is String && row['serverId'] is String)
              row['app'] as String: row['serverId'] as String,
        }),
        splitApps: [
          for (final e in (j['splitApps'] as List? ?? [])) e.toString()
        ],
      );

  Map<String, dynamic> toJson() => {
        for (final k in advancedDefaults.keys) k: option(k),
        'autoConnect': autoConnect,
        'routingMode': routingMode,
        'dnsMode': dnsMode,
        'tunEnabled': tunEnabled,
        'killSwitch': killSwitch,
        'allowLan': allowLan,
        'mixedPort': mixedPort,
        'testTimeoutMs': testTimeoutMs,
        'updateOnStart': updateOnStart,
        'theme': theme,
        'logRetention': logRetention,
        'connectionTestUrl': connectionTestUrl,
        'clashApiPort': clashApiPort,
        'corePath': corePath,
        'helperPath': helperPath,
        'mtu': mtu,
        'testConcurrency': testConcurrency,
        'healthIntervalSec': healthIntervalSec,
        'updateChannel': updateChannel,
        'updateAutoCheck': updateAutoCheck,
        'autoSyncSubs': autoSyncSubs,
        'splitMode': splitMode,
        'splitApps': splitApps,
        'domainRules': domainRules,
        'perAppServers': perAppServers,
        'appRoutes': [
          for (final e in appRoutes.entries) {'app': e.key, 'serverId': e.value}
        ],
      };
}
