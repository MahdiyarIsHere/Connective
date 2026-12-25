import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'android_bridge.dart';

/// A GitHub release that is newer than the running build.
class AndroidRelease {
  final String version; // tag without leading v, e.g. 6.0.4
  final String name;
  final String body;
  final String htmlUrl;
  final String? apkUrl;
  final String? apkName;
  // GitHub asset digest ("sha256:<hex>") when the API provides one;
  // verified against the downloaded bytes before install.
  final String? apkDigest;

  const AndroidRelease({
    required this.version,
    required this.name,
    required this.body,
    required this.htmlUrl,
    this.apkUrl,
    this.apkName,
    this.apkDigest,
  });
}

/// Android self-update: anonymous GitHub Releases check + staged APK
/// download + system installer hand-off. Desktop updates stay with
/// the Go daemon's signed-manifest flow; Android has no updater
/// asset pipeline yet, so when a release carries no `.apk` asset the
/// Update action opens the release page instead of faking an install.
/// Channel + auto-check preferences persist locally (the mobile
/// engine has no updater settings of its own).
class AndroidUpdateService extends ChangeNotifier {
  AndroidUpdateService({required this.bridge, http.Client? client})
      : _client = client ?? http.Client(),
        _ownsClient = client == null;

  final AndroidBridge bridge;
  final http.Client _client;
  final bool _ownsClient;

  static const _owner = 'MahdiyarIsHere';
  static const _repo = 'Connective';
  static const _kChannel = 'android_update_channel';
  static const _kLastCheck = 'android_update_lastcheck_ms';
  static const _kAutoCheck = 'android_update_autocheck';
  static const _kAutoSync = 'android_update_autosync';
  static const _kAutoSyncAt = 'android_update_autosync_ms';
  // Last release this app handed to the system installer. Android
  // hotfix builds (6.0.4-android.1) ship a BARE versionName (6.0.4),
  // so without this stamp the hourly check re-offers the installed
  // hotfix forever.
  static const _kInstalledRelease = 'android_installed_release';

  bool checking = false;
  bool downloading = false;
  double? downloadProgress; // 0..1 when content-length is known
  AndroidRelease? available;
  String? error;
  DateTime? lastChecked;
  String channel = 'stable'; // 'stable' | 'beta'
  bool autoCheck = true;

  String? _currentVersion;
  String? _installedRelease;
  bool _installSettingsOpened = false;

  bool get updateAvailable => available != null;
  bool get installSettingsOpened => _installSettingsOpened;

  Future<void> loadPrefs() async {
    try {
      final p = await SharedPreferences.getInstance();
      channel = p.getString(_kChannel) ?? 'stable';
      autoCheck = p.getBool(_kAutoCheck) ?? true;
      _installedRelease = p.getString(_kInstalledRelease);
      final ms = p.getInt(_kLastCheck);
      if (ms != null) lastChecked = DateTime.fromMillisecondsSinceEpoch(ms);
    } catch (_) {
      // Headless/test: defaults stand.
    }
    notifyListeners();
  }

  Future<void> setChannel(String c) async {
    if (c != channel) available = null;
    channel = c;
    notifyListeners();
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(_kChannel, c);
    } catch (_) {}
  }

  Future<void> setAutoCheck(bool v) async {
    autoCheck = v;
    notifyListeners();
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_kAutoCheck, v);
    } catch (_) {}
  }

  /// Auto-sync-subscriptions preference (Updates screen switch). The
  /// shell stamps the last run via [stampAutoSync] after a launch sync.
  Future<bool> autoSyncEnabled() async {
    try {
      final p = await SharedPreferences.getInstance();
      return p.getBool(_kAutoSync) ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setAutoSync(bool v) async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setBool(_kAutoSync, v);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> stampAutoSync() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt(_kAutoSyncAt, DateTime.now().millisecondsSinceEpoch);
    } catch (_) {}
  }

  Future<bool> autoSyncDue() async {
    if (!await autoSyncEnabled()) return false;
    try {
      final p = await SharedPreferences.getInstance();
      final ms = p.getInt(_kAutoSyncAt);
      if (ms == null) return true;
      return DateTime.now().difference(
                DateTime.fromMillisecondsSinceEpoch(ms),
              ) >=
          const Duration(hours: 12);
    } catch (_) {
      return false;
    }
  }

  Future<String?> _readInstalledRelease() async {
    try {
      final p = await SharedPreferences.getInstance();
      return p.getString(_kInstalledRelease);
    } catch (_) {
      return null;
    }
  }

  /// Running app version (`versionName` via debug.info), cached.
  Future<String> currentVersion() async {
    if (_currentVersion != null) return _currentVersion!;
    try {
      final info = await bridge.debugInfo();
      final v = info['versionName']?.toString();
      if (v != null && v.isNotEmpty) _currentVersion = v;
    } catch (_) {}
    // Unknown stays unknown (''): callers must NOT treat it as
    // 0.0.0 — that made every check "offer" an update, including
    // downgrades, whenever debugInfo failed.
    return _currentVersion ?? '';
  }

  /// Compare dotted versions with an optional `-pre.release` suffix,
  /// segment-wise (numeric segments compare numerically, so
  /// `beta.10 > beta.2`). A bare release outranks its prereleases
  /// (`6.1.0-beta.1 < 6.1.0`) EXCEPT Android platform builds:
  /// `6.0.4-android.1` is a newer Android build OF 6.0.4 and must
  /// outrank the bare `6.0.4` an installed APK reports, or the beta
  /// channel could never offer it to 6.0.4 installs.
  static int compareVersions(String a, String b) {
    ({List<int> core, List<String> pre}) parse(String v) {
      final s = v.trim().replaceFirst(RegExp(r'^[vV]'), '');
      final dash = s.indexOf('-');
      final core =
          dash < 0 ? s : s.substring(0, dash);
      final pre = dash < 0 ? '' : s.substring(dash + 1);
      return (
        core: [
          for (final part in core.split('.')) int.tryParse(part) ?? 0
        ],
        pre: pre.isEmpty ? const [] : pre.split('.'),
      );
    }

    final pa = parse(a);
    final pb = parse(b);
    final coreN =
        pa.core.length > pb.core.length ? pa.core.length : pb.core.length;
    for (var i = 0; i < coreN; i++) {
      final x = i < pa.core.length ? pa.core[i] : 0;
      final y = i < pb.core.length ? pb.core[i] : 0;
      if (x != y) return x.compareTo(y);
    }
    if (pa.pre.isEmpty && pb.pre.isEmpty) return 0;
    if (pa.pre.isEmpty) {
      return pb.pre.first == 'android' ? -1 : 1;
    }
    if (pb.pre.isEmpty) {
      return pa.pre.first == 'android' ? 1 : -1;
    }
    final preN = pa.pre.length < pb.pre.length ? pa.pre.length : pb.pre.length;
    for (var i = 0; i < preN; i++) {
      final x = pa.pre[i];
      final y = pb.pre[i];
      final xi = int.tryParse(x);
      final yi = int.tryParse(y);
      final c = (xi != null && yi != null) ? xi.compareTo(yi) : x.compareTo(y);
      if (c != 0) return c;
    }
    return pa.pre.length.compareTo(pb.pre.length);
  }

  AndroidRelease? _parseRelease(Map<String, dynamic> j,
      {List<String> preferredAbis = const []}) {
    final tag = (j['tag_name'] as String?)?.trim();
    if (tag == null || tag.isEmpty || j['draft'] == true) return null;
    String? apkUrl;
    String? apkName;
    String? apkDigest;
    final assets = j['assets'];
    if (assets is List) {
      final apks = [
        for (final a in assets)
          if (a is Map &&
              (a['name']?.toString() ?? '').toLowerCase().endsWith('.apk'))
            a,
      ];
      // ABI-aware pick: prefer the asset matching this device's
      // ABI list (debugInfo SUPPORTED_ABIS) over the first .apk.
      Map<dynamic, dynamic>? chosen;
      for (final abi in preferredAbis) {
        final token = abi == 'arm64-v8a' ? 'arm64' : abi;
        for (final a in apks) {
          final name = a['name'].toString().toLowerCase();
          if (name.contains(token.toLowerCase())) {
            chosen = a;
            break;
          }
        }
        if (chosen != null) break;
      }
      chosen ??= apks.isEmpty ? null : apks.first;
      if (chosen != null) {
        apkName = chosen['name'].toString();
        apkUrl = chosen['browser_download_url']?.toString();
        apkDigest = chosen['digest']?.toString();
      }
    }
    return AndroidRelease(
      version: tag.startsWith('v') ? tag.substring(1) : tag,
      name: (j['name'] as String?)?.trim().isNotEmpty == true
          ? j['name'] as String
          : tag,
      body: (j['body'] as String?) ?? '',
      htmlUrl: (j['html_url'] as String?) ?? '',
      apkUrl: apkUrl,
      apkName: apkName,
      apkDigest: apkDigest,
    );
  }

  /// Check for a newer release on [channel] (defaults to the stored
  /// channel). Returns true when an update is available.
  Future<bool> check({String? channel}) async {
    if (checking) return available != null;
    checking = true;
    error = null;
    notifyListeners();
    try {
      final current = await currentVersion();
      if (current.isEmpty) {
        // Never guess: an unknown installed version must not turn
        // into a fake 0.0.0 that "offers" a downgrade.
        error = 'Could not determine the installed version.';
        return false;
      }
      final ch = channel ?? this.channel;
      final uri = ch == 'beta'
          ? Uri.parse(
              'https://api.github.com/repos/$_owner/$_repo/releases?per_page=20')
          : Uri.parse(
              'https://api.github.com/repos/$_owner/$_repo/releases/latest');
      final resp = await _client.get(
        uri,
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 20));
      lastChecked = DateTime.now();
      try {
        final p = await SharedPreferences.getInstance();
        await p.setInt(
            _kLastCheck, lastChecked!.millisecondsSinceEpoch);
      } catch (_) {}
      if (resp.statusCode == 403 || resp.statusCode == 429) {
        error = 'GitHub rate limit reached — try again later.';
        return false;
      }
      if (resp.statusCode != 200) {
        error = 'Update check failed (HTTP ${resp.statusCode}).';
        return false;
      }
      final decoded = jsonDecode(resp.body);
      // Device ABIs for asset selection (best-effort).
      var preferredAbis = const <String>[];
      try {
        final info = await bridge.debugInfo();
        preferredAbis = [
          for (final a in (info['abis'] as List? ?? const [])) a.toString(),
        ];
      } catch (_) {}
      AndroidRelease? rel;
      if (decoded is Map<String, dynamic>) {
        rel = _parseRelease(decoded, preferredAbis: preferredAbis);
      } else if (decoded is List) {
        // Highest applicable version wins — NOT the first list
        // entry. GitHub orders by creation date, so a later-created
        // backport (or an equal-version desktop release) used to
        // shadow a newer Android build further down the list (the
        // beta channel never offered v6.0.4-android.1 to 6.0.4).
        for (final e in decoded) {
          if (e is Map<String, dynamic>) {
            final cand = _parseRelease(e, preferredAbis: preferredAbis);
            if (cand != null &&
                (rel == null ||
                    compareVersions(cand.version, rel.version) > 0)) {
              rel = cand;
            }
          }
        }
      }
      if (rel == null) {
        error = 'No releases found.';
        return false;
      }
      // Floor = max(reported versionName, last release handed to the
      // installer): an installed 6.0.4-android.1 reports bare 6.0.4,
      // and comparing against the bare name re-offered it forever.
      var floor = current;
      _installedRelease ??= await _readInstalledRelease();
      final installed = _installedRelease;
      if (installed != null && compareVersions(installed, floor) > 0) {
        floor = installed;
      }
      if (compareVersions(rel.version, floor) > 0) {
        available = rel;
        return true;
      }
      available = null;
      return false;
    } catch (e) {
      error = 'Could not check for updates. Check your connection.';
      return false;
    } finally {
      checking = false;
      notifyListeners();
    }
  }

  /// Install the available release: download its APK asset when the
  /// release carries one and hand it to the system installer;
  /// otherwise open the release page in the browser.
  Future<void> install() async {
    final rel = available;
    if (rel == null || downloading) return;
    _installSettingsOpened = false;
    if (rel.apkUrl == null) {
      if (rel.htmlUrl.isNotEmpty) await bridge.openUrl(rel.htmlUrl);
      return;
    }
    downloading = true;
    downloadProgress = null;
    notifyListeners();
    try {
      final dir = await bridge.appFilesDir();
      if (dir.isEmpty) {
        error = 'Update storage is unavailable on this device.';
        return;
      }
      final updateDir = Directory('$dir/updates')..createSync(recursive: true);
      final file = File('${updateDir.path}/update.apk');
      final req = http.Request('GET', Uri.parse(rel.apkUrl!));
      final streamed = await _client.send(req).timeout(
            const Duration(minutes: 10),
            onTimeout: () => throw TimeoutException('download timed out'),
          );
      if (streamed.statusCode != 200) {
        error = 'Download failed (HTTP ${streamed.statusCode}).';
        return;
      }
      final total = streamed.contentLength;
      var received = 0;
      // Overall deadline for the BODY, not just headers: the send()
      // timeout above bounds time-to-headers only, and a stalled
      // body previously hung the install forever.
      final deadline = DateTime.now().add(const Duration(minutes: 10));
      final sink = file.openWrite();
      try {
        await for (final chunk in streamed.stream) {
          if (DateTime.now().isAfter(deadline)) {
            throw TimeoutException('download timed out');
          }
          sink.add(chunk);
          received += chunk.length;
          if (total != null && total > 0) {
            downloadProgress = received / total;
            notifyListeners();
          }
        }
      } finally {
        await sink.close();
      }
      if (total != null && total > 0 && received != total) {
        error = 'Download was incomplete — not installing.';
        try {
          await file.delete();
        } catch (_) {}
        return;
      }
      final digest = rel.apkDigest;
      if (digest != null && digest.startsWith('sha256:')) {
        final actual =
            crypto.sha256.convert(await file.readAsBytes()).toString();
        if ('sha256:$actual' != digest) {
          error = 'Downloaded update failed verification — not installing.';
          try {
            await file.delete();
          } catch (_) {}
          return;
        }
      }
      final opened = await bridge.installApk(file.path, rel.version);
      _installSettingsOpened = !opened;
      if (opened) {
        // Stamp BEFORE the system installer replaces us: next launch
        // (still bare versionName) must not re-offer this release.
        _installedRelease = rel.version;
        available = null;
        try {
          final p = await SharedPreferences.getInstance();
          await p.setString(_kInstalledRelease, rel.version);
        } catch (_) {}
      }
      if (!opened) {
        error =
            'Allow installs for Connective in system settings, then tap Update again.';
      }
    } catch (e) {
      error = 'The update could not be downloaded.';
    } finally {
      downloading = false;
      downloadProgress = null;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_ownsClient) _client.close();
    super.dispose();
  }
}
