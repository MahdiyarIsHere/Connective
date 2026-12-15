import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/server.dart';
import '../models/stats.dart';
import '../models/subscription.dart';

const sortLabels = {
  'original': 'Original order',
  'latency': 'Latency',
  'download': 'Download speed',
  'balanced': 'Balanced',
  'gaming': 'Gaming',
  'streaming': 'Streaming',
  'stable': 'Reliability',
  'country': 'Country',
  'name': 'Name',
  'favorites': 'Favorites first',
  'recent': 'Recently connected'
};

/// Local measurements use opaque record IDs. No link, hostname or log text
/// belongs in this document.
class Insights extends ChangeNotifier {
  SharedPreferences? _prefs;
  Timer? _flush;
  Map<String, dynamic> _data = {};
  TrafficStats? _previous;
  String? _lastServer;
  int get days =>
      const [1, 7, 30, 90].contains(_data['days']) && _data['days'] is int
          ? _data['days']
          : 30;
  bool flag(String key) => _data[key] == true;
  String value(String key, [String fallback = '']) =>
      _data[key] is String ? _data[key] : fallback;
  Map<String, dynamic> group(String key) => _data[key] is Map<String, dynamic>
      ? _data[key]
      : _data[key] = <String, dynamic>{};
  List get timeline =>
      _data['timeline'] is List ? _data['timeline'] : _data['timeline'] = [];
  List<String> get recentServerIds =>
      group('recent').keys.toList(growable: false);

  void rememberServer(String id) {
    if (id.isEmpty) return;
    final recent = group('recent')..remove(id);
    _data['recent'] = <String, dynamic>{
      id: DateTime.now().millisecondsSinceEpoch,
      for (final entry in recent.entries.take(11)) entry.key: entry.value,
    };
    _dirty();
  }

  int revision = 0;
  Future<void> load() async {
    try {
      _prefs = await SharedPreferences.getInstance();
      final decoded = jsonDecode(_prefs!.getString('insights.v1') ?? '{}');
      if (decoded is Map<String, dynamic>) _data = decoded;
    } catch (_) {
      _data = {};
    }
    if (_prefs?.get('appLock') == true) _data['lock'] = true;
    if (!sortLabels.containsKey(_data['sort'])) _data.remove('sort');
    group('profiles').removeWhere((_, p) =>
        p is! Map ||
        !sortLabels.containsKey(p['sort']) ||
        (p.containsKey('mtu') && p['mtu'] is! int) ||
        ['routingMode', 'dnsMode', 'splitMode', 'sort']
            .any((k) => p[k] is! String) ||
        ['connect', 'blockDownload', 'killSwitch', 'tunEnabled']
            .any((k) => p[k] is! bool) ||
        ['splitApps', 'domainRules'].any(
            (k) => p[k] is! List || !(p[k] as List).every((e) => e is String)));
    group('alerts').removeWhere((_, v) => v is! String);
    group('traffic').removeWhere((_, r) =>
        r is! Map ||
        ['at', 'sessions', 'duration', 'up', 'down'].any((k) => r[k] is! int) ||
        ['server', 'sub', 'day'].any((k) => r[k] is! String) ||
        DateTime.tryParse(r['day']) == null);
    group('samples').removeWhere((_, entries) =>
        entries is! List ||
        entries.any((e) =>
            e is! List ||
            e.length != 5 ||
            e[0] is! int ||
            e[1] is! bool ||
            e[2] != null && e[2] is! int ||
            e[3] != null && e[3] is! int ||
            e[4] is! bool));
    bool invalidTime(dynamic v) => v is! int || v < 0 || v > 8640000000000000;
    group('recent').removeWhere((id, at) => id.isEmpty || invalidTime(at));
    timeline.removeWhere((e) =>
        e is! List || e.length != 2 || invalidTime(e[0]) || e[1] is! String);
    if (invalidTime(_data['lastSuccess'])) _data.remove('lastSuccess');
    prune();
  }

  void save() {
    _flush?.cancel();
    _flush = null;
    _prefs?.setString('insights.v1', jsonEncode(_data));
  }

  void _dirty() {
    if (_prefs != null) _flush ??= Timer(const Duration(seconds: 15), save);
  }

  void set(String key, dynamic v) {
    _data[key] = v;
    if (key == 'lock') _prefs?.setBool('appLock', v);
    if (key == 'days') prune();
    save();
    notifyListeners();
  }

  void saveAppearance(
      {required String accent,
      required String dial,
      required String spacing,
      required bool reduceMotion,
      required bool hideTraffic}) {
    _data.addAll({
      'accent': accent,
      'dial': dial,
      'hideRobot': dial != 'robot',
      'serverSpacing': spacing,
      'reduceMotion': reduceMotion,
      'hideTraffic': hideTraffic,
    });
    save();
    notifyListeners();
  }

  String get dial => flag('hideRobot')
      ? (value('dial') == 'shield' ? 'shield' : 'power')
      : 'robot';
  double serverPadding(double normal) => switch (value('serverSpacing')) {
        'compact' => normal / 2,
        'roomy' => normal + 6,
        _ => normal,
      };

  void clear() {
    for (final key in [
      'traffic',
      'recent',
      'samples',
      'timeline',
      'lastSuccess',
      'lastPath'
    ]) {
      _data.remove(key);
    }
    revision++;
    _previous = null;
    save();
    notifyListeners();
  }

  void prune() {
    revision++;
    final now = DateTime.now();
    final cutoff = DateTime(now.year, now.month, now.day - days + 1)
        .millisecondsSinceEpoch;
    group('traffic').removeWhere((_, row) => row['at'] < cutoff);
    group('recent').removeWhere((_, at) => at < cutoff);
    final recent = group('recent');
    if (recent.length > 12) {
      _data['recent'] =
          Map<String, dynamic>.fromEntries(recent.entries.take(12));
    }
    group('samples').removeWhere((_, entries) {
      (entries as List).removeWhere((e) => e[0] < cutoff);
      return entries.isEmpty;
    });
    timeline.removeWhere((e) => e[0] < cutoff);
    if ((_data['lastSuccess'] ?? 0) < cutoff) {
      _data.remove('lastSuccess');
      _data.remove('lastPath');
    }
    _dirty();
  }

  int? get lastSuccess => _data['lastSuccess'];
  void transition(String from, String to, String id, {String? path}) {
    if (from == to) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    timeline.insert(0, [now, to]);
    if (timeline.length > 60) timeline.removeLast();
    if (to == 'connected') {
      rememberServer(id);
      _data['lastSuccess'] = now;
      _data['lastPath'] = path;
    }
    final drop = from == 'connected' && (to == 'error' || to == 'reconnecting');
    if (to == 'connected' || to == 'error' || drop) {
      sample(id, ok: to == 'connected', drop: drop);
    }
    if (to != 'connected') _previous = null;
    _dirty();
  }

  void sample(String id,
      {required bool ok, int? ms, int? speed, bool drop = false}) {
    if (id.isEmpty) return;
    revision++;
    final List list = group('samples').putIfAbsent(id, () => []);
    list.add([DateTime.now().millisecondsSinceEpoch, ok, ms, speed, drop]);
    if (list.length > 40) list.removeAt(0);
    _dirty();
  }

  int? score(Server s, String mode) {
    final List rows = group('samples')[s.id] ?? [];
    if (rows.isEmpty && s.latencyMs < 0 && s.downloadBps <= 0) return null;
    final delays = [
      for (final e in rows)
        if (e[1] && e[2] != null && e[2] >= 0) e[2] as int
    ];
    final speeds = [
      for (final e in rows)
        if (e[1] && e[3] != null && e[3] > 0) e[3] as int
    ];
    double mean(List<int> v, int fallback) =>
        v.isEmpty ? fallback.toDouble() : v.reduce((a, b) => a + b) / v.length;
    final latency = mean(delays, s.latencyMs),
        speed = mean(speeds, s.downloadBps);
    final jitter = delays.length < 2
        ? 0
        : delays.map((v) => (v - latency).abs()).reduce((a, b) => a + b) /
            delays.length;
    final stability = rows.isEmpty
        ? 0.5
        : rows.where((e) => e[1]).length /
            (rows.length + rows.where((e) => e[4]).length);
    final ping = latency < 0 ? 0.0 : 1 / (1 + (latency + jitter * 2) / 150);
    final throughput = speed <= 0 ? 0.0 : speed / (speed + 2000000);
    final age = rows.isEmpty
        ? 0.8
        : 1.0 /
            (1 +
                (DateTime.now().millisecondsSinceEpoch - rows.last[0] as int)
                        .abs() /
                    2592000000);
    final raw = switch (mode) {
      'gaming' => ping * .8 + stability * .2,
      'streaming' => throughput * .8 + stability * .2,
      'stable' => stability * .9 + ping * .1,
      _ => ping * .4 + stability * .4 + throughput * .2
    };
    return (raw * age * 100 * (s.health == 'unhealthy' ? 0.0 : 1.0)).round();
  }

  void traffic(Server? server, TrafficStats stats, {DateTime? at}) {
    final p = _previous;
    final same = server?.id == _lastServer;
    _previous = stats.connected ? stats : null;
    _lastServer = server?.id;
    if (server == null || !stats.connected) return;
    final now = at ?? DateTime.now();
    final day = now.toIso8601String().substring(0, 10);
    final bucket = group('traffic').putIfAbsent(
        '$day/${server.id}',
        () => {
              'server': server.id,
              'sub': server.subscriptionId,
              'day': day,
              'up': 0,
              'down': 0,
              'duration': 0,
              'sessions': 0
            });
    bucket['at'] = now.millisecondsSinceEpoch;
    if (!same || p == null || p.durationMs > stats.durationMs) {
      bucket['sessions']++;
      if (stats.durationMs <= 5000) {
        bucket['up'] += math.max(0, stats.upTotal);
        bucket['down'] += math.max(0, stats.downTotal);
        bucket['duration'] += math.max(0, stats.durationMs);
      }
    } else {
      bucket['up'] += math.max(0, stats.upTotal - p.upTotal);
      bucket['down'] += math.max(0, stats.downTotal - p.downTotal);
      bucket['duration'] += stats.durationMs - p.durationMs;
    }
    _dirty();
  }

  List<String> reminders(Subscription s, DateTime now) {
    final t = s.traffic;
    final remaining = t.expire?.difference(now).inSeconds;
    final percent = (t.usedFraction * 100).floor();
    final notices = <String>[];
    final markers = group('alerts');
    void check(String field, String token, String message) {
      final key = '${s.id}/$field';
      final previous = markers[key];
      if (previous == token) return;
      markers[key] = token;
      _dirty();
      if (token.isNotEmpty && (field != 'count' || previous != null)) {
        notices.add(message);
      }
    }

    final quota = [100, 90, 80].where((i) => i <= percent).firstOrNull;
    final limit = remaining == null || !t.hasExp
        ? null
        : [0, 1, 3, 7].where((i) => remaining <= 86400 * i).firstOrNull;
    check(
        'expiry',
        limit == null ? '' : '${t.expire}/$limit',
        limit == 0
            ? 'Subscription expired'
            : 'Expires within $limit day${limit == 1 ? '' : 's'}');
    check('quota', quota?.toString() ?? '', '$percent% of quota used');
    check('refresh', s.lastError.isEmpty ? '' : 'failed', 'Refresh failed');
    final old = int.tryParse(markers['${s.id}/count'] ?? '') ?? s.serverCount;
    final delta = s.serverCount - old;
    check('count', '${s.serverCount}',
        '${delta.abs()} servers ${delta > 0 ? 'added' : 'removed'}');
    if (notices.isNotEmpty) save();
    return notices;
  }

  @override
  void dispose() {
    save();
    super.dispose();
  }
}
