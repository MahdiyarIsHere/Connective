import 'dart:convert';
import 'dart:io';

import 'package:connective/main.dart' as app;
import 'package:connective/state/app_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Loopback destinations bypass the proxy. Only the two test servers map
// this documentation address to the local HTTP fixture, so a successful
// probe proves the selected server actually carried the request.
const _probeUrl = 'http://192.0.2.1/generate_204';

/// Phase-4 acceptance drive: REAL app window + REAL backend + REAL core.
/// Runs on the Linux desktop (flutter test integration_test -d linux).
/// Backend is proxy-only loopback; no privileges, no system changes.
///
/// Flow mirrors spec §32: launch → backend → IPC → subscription →
/// servers → test → manual selection → connect → traffic/stats →
/// same-server recovery → retry limit → manual switch → disconnect → cleanup.
void main() {
  const ss1Port = 18688;
  const ss2Port = 18689;
  const subPort = 18680;
  const mixedPort = 11848;
  const clashPort = 17796;
  const b64 = 'YWVzLTEyOC1nY206Y29ubmVjdGl2ZS1lMmUtdGVzdA==';

  HttpServer? subServer;
  final procs = <Process>[];
  final ssByPort = <int, Process>{};
  final cfgFiles = <File>[];
  AppStore? storeOrNull;
  Directory? homeDir;
  Process? backend;
  // Bounded tail of child stdout/stderr. Draining is not optional:
  // an undrained pipe fills (~64 KiB) and the child then blocks on
  // write, hanging the drive with no diagnostic at all.
  final childLog = <String>[];
  final exited = <Process, int>{};

  String logTail() {
    final flat = childLog.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    return flat.length <= 500 ? flat : flat.substring(flat.length - 500);
  }

  void watchChild(Process proc, String label) {
    for (final stream in [proc.stdout, proc.stderr]) {
      stream.transform(utf8.decoder).listen((chunk) {
        childLog.add('$label:$chunk');
        while (childLog.join().length > 4000 && childLog.length > 1) {
          childLog.removeAt(0);
        }
      }, onError: (_) {});
    }
    proc.exitCode.then((code) => exited[proc] = code);
  }

  Future<void> waitListening(int port, Process proc, String label) async {
    for (var i = 0; i < 50; i++) {
      final code = exited[proc];
      if (code != null) {
        throw StateError(
            'connect-diag $label exited code=$code log=${logTail()}');
      }
      try {
        final sock = await Socket.connect('127.0.0.1', port,
            timeout: const Duration(milliseconds: 200));
        await sock.close();
        return;
      } catch (_) {
        await Future.delayed(const Duration(milliseconds: 200));
      }
    }
    throw StateError(
        'connect-diag $label never listened on $port log=${logTail()}');
  }

  Future<Process> startSS(int port) async {
    final dir = Directory.systemTemp;
    final cfg = File(
        '${dir.path}/drive-ss$port-${DateTime.now().millisecondsSinceEpoch}.json');
    await cfg.writeAsString(json.encode({
      'log': {'level': 'warning'},
      'dns': {
        'servers': [
          {'tag': 'local-dns', 'type': 'local'}
        ],
        'final': 'local-dns'
      },
      'inbounds': [
        {
          'type': 'shadowsocks',
          'tag': 'ss-in',
          'listen': '127.0.0.1',
          'listen_port': port,
          'method': 'aes-128-gcm',
          'password': 'connective-e2e-test'
        }
      ],
      'outbounds': [
        {'type': 'direct', 'tag': 'direct'}
      ],
      'route': {
        'rules': [
          {
            'ip_cidr': ['192.0.2.1/32'],
            'action': 'route',
            'outbound': 'direct',
            'override_address': '127.0.0.1',
            'override_port': subPort,
          }
        ],
        'final': 'direct',
      }
    }));
    cfgFiles.add(cfg);
    final sb = await _singBox();
    final p = await Process.start(sb, ['run', '-c', cfg.path]);
    procs.add(p);
    ssByPort[port] = p;
    watchChild(p, 'ss$port');
    // Returning before sing-box binds (or after it died on a port
    // clash / bad config) made ping/connect fail far downstream
    // with nothing pointing at the real cause.
    await waitListening(port, p, 'ss$port');
    return p;
  }

  setUp(() async {
    await startSS(ss1Port);
    await startSS(ss2Port);
    subServer = await HttpServer.bind('127.0.0.1', subPort);
    subServer!.listen((req) async {
      if (req.uri.path == '/generate_204') {
        req.response.statusCode = HttpStatus.noContent;
        await req.response.close();
        return;
      }
      if (req.uri.path != '/sub') {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      const body =
          'ss://$b64@127.0.0.1:$ss1Port#Drive1\nss://$b64@127.0.0.1:$ss2Port#Drive2\n';
      req.response.headers.set('subscription-userinfo',
          'upload=1; download=2; total=100; expire=1780000000');
      req.response.write(body);
      await req.response.close();
    });
    // Real backend with isolated HOME (no pollution of the real store).
    // Windows daemons ignore $HOME, so the data dir is pinned explicitly.
    final home = await Directory.systemTemp.createTemp('drivehome');
    homeDir = home;
    final labHome = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
    final daemonBin = Platform.isWindows
        ? '$labHome/.local/share/connective/lab-bin/connectived.exe'
        : '$labHome/.local/share/connective/lab-bin/connectived';
    final dataDir = Platform.isWindows
        ? '${home.path}/data'
        : '${home.path}/.local/share/connective';
    backend = await Process.start(daemonBin, [], environment: {
      'HOME': home.path,
      'CONNECTIVE_DATA_DIR': dataDir,
    });
    watchChild(backend!, 'backend');
    final sock = '$dataDir/connectived.sock';
    var sockReady = false;
    for (var i = 0; i < 50 && !sockReady; i++) {
      final code = exited[backend];
      if (code != null) {
        throw StateError(
            'connect-diag backend exited code=$code log=${logTail()}');
      }
      await Future.delayed(const Duration(milliseconds: 200));
      sockReady = await File(sock).exists();
    }
    if (!sockReady) {
      throw StateError(
          'connect-diag backend socket never appeared log=${logTail()}');
    }
    final store = AppStore();
    storeOrNull = store;
    await store.boot(sock);
    await store.updateSettings(store.settings.copyWith(
      tunEnabled: false,
      killSwitch: false,
      mixedPort: mixedPort,
      clashApiPort: clashPort,
      corePath: await _singBox(),
      testConcurrency: 5,
      connectionTestUrl: _probeUrl,
      // Bound retries so the drive can also exercise a prolonged outage.
      healthIntervalSec: 5,
      advanced: const {'reconnectSec': 5, 'retryLimit': 2},
      updateOnStart: false,
    ));
    expect(store.settings.connectionTestUrl, _probeUrl,
        reason: 'connect-diag test settings rejected: ${store.lastError}');
  });

  tearDown(() async {
    final store = storeOrNull;
    if (store != null) {
      try {
        if (store.connectionState == 'connected' ||
            store.connectionState == 'degraded') {
          await store.toggleConnection();
        }
      } catch (_) {}
      try {
        for (final s in List.of(store.subscriptions)) {
          await store.removeSubscription(s.id);
        }
      } catch (_) {}
      store.dispose();
      storeOrNull = null;
    }
    backend?.kill(ProcessSignal.sigterm);
    for (final p in procs) {
      try {
        p.kill(ProcessSignal.sigterm);
      } catch (_) {}
    }
    await Future.delayed(const Duration(seconds: 1));
    backend?.kill(ProcessSignal.sigkill);
    for (final p in procs) {
      try {
        p.kill(ProcessSignal.sigkill);
      } catch (_) {}
    }
    await subServer?.close(force: true);
    subServer = null;
    try {
      await homeDir?.delete(recursive: true);
    } catch (_) {}
    homeDir = null;
    for (final cfg in cfgFiles) {
      try {
        await cfg.delete();
      } catch (_) {}
    }
    cfgFiles.clear();
    ssByPort.clear();
    procs.clear();
  });

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 300));
    }
  }

  testWidgets('full acceptance flow', (tester) async {
    final store = storeOrNull!;
    await tester.pumpWidget(
        app.ConnectiveApp(store: store, launcher: null));
    await settle(tester);

    // Dashboard: empty state with the consolidated toolbar.
    expect(find.textContaining('No servers yet'), findsOneWidget);
    expect(find.byKey(const Key('dash-tun-toggle')), findsOneWidget);
    expect(find.byKey(const Key('dash-add-subscription')), findsOneWidget);

    // Add subscription through the REAL dialog.
    await tester
        .ensureVisible(find.byKey(const Key('dash-add-subscription')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('dash-add-subscription')));
    await settle(tester);
    await tester.enterText(
        find.widgetWithText(TextField, 'Name'), 'DriveTest');
    await tester.enterText(find.widgetWithText(
        TextField, 'Subscription URL (https://…)'),
        'http://127.0.0.1:$subPort/sub');
    await tester.tap(find.text('Save'));
    await settle(tester);

    // Save is async (backend round-trip): wait for the row to exist
    // instead of tapping whatever sync icon happens to be first in
    // the tree before the subscription has even landed.
    for (var i = 0; i < 20 && store.subscriptions.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 500));
    }
    expect(store.subscriptions, isNotEmpty,
        reason:
            'connect-diag no subscription after Save err=${store.lastError}');
    final subId = store.subscriptions.first.id;

    // Update now through the REAL (keyed) update button.
    final updateBtn = find.byKey(Key('dash-sub-update-$subId'));
    await tester.ensureVisible(updateBtn);
    await settle(tester);
    await tester.tap(updateBtn);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(seconds: 1));
      if (store.servers.length == 2) break;
    }
    expect(store.servers, hasLength(2),
        reason:
            'connect-diag servers=${store.servers.length} err=${store.lastError}');
    await settle(tester);

    // Subscription landed with its servers visible.
    expect(find.text('Drive1'), findsWidgets);

    // Both local servers must complete a real delay test through the menu.
    final tests = find.byKey(const Key('dash-test-all'));
    await tester.ensureVisible(tests);
    await settle(tester);
    await tester.tap(tests);
    await settle(tester);
    await tester.tap(find.text('Real delay test'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(seconds: 1));
      if (store.servers.every((s) => s.latencyMs >= 0)) break;
    }
    expect(store.servers.map((s) => s.latencyMs),
        allOf(hasLength(2), everyElement(greaterThanOrEqualTo(0))),
        reason: 'connect-diag delay test failed: ${store.lastError}');

    // Manual-only: pick Drive1 first, connect never invents a target.
    final drive1 = store.servers.firstWhere((s) => s.name == 'Drive1');
    await tester.runAsync(() => store.selectServer(drive1.id));
    await settle(tester);
    expect(store.selectedServerId, drive1.id,
        reason: 'connect-diag select err=${store.lastError}');

    // Connect through the REAL dashboard button.
    await tester.ensureVisible(find.byKey(const Key('connect-button')));
    await settle(tester);
    await tester
        .tap(find.byKey(const Key('connect-button')));
    var connected = false;
    for (var i = 0; i < 15 && !connected; i++) {
      await tester.pump(const Duration(seconds: 2));
      connected =
          find.text('Connected').evaluate().isNotEmpty;
    }
    expect(connected, isTrue, reason: 'connect-diag state=${store.connectionState} err=${store.lastError}');
    await settle(tester);

    // Real traffic + real stats through the live core.
    final code = await tester.runAsync(() => _curlProxyRetry(mixedPort)) ?? 0;
    final ssRes = await tester.runAsync(() => Process.run(
        'bash', ['-c', 'ss -tlnp 2>/dev/null | grep -E "11848|17796|18688"; ps aux | grep -E "sing-box|connectived" | grep -v grep || true']));
    // ignore: avoid_print
    print('connect-diag ss ${ssRes?.stdout}');
    await store.refreshLogs();
    final diagLines = [
      for (final e in store.logs)
        if (e.message.contains('degraded') ||
            e.message.contains('verification') ||
            e.message.contains('sysproxy') ||
            e.message.contains('core:'))
          e.message.length > 220
              ? e.message.substring(0, 220)
              : e.message,
    ];
    expect(code, 204,
        reason:
            'connect-diag curl=$code state=${store.connectionState} err=${store.lastError} mixed=${store.settings.mixedPort} active=${store.activeServerId} down=${store.stats.downTotal} ${diagLines.reversed.take(3).join(' | ')}');
    for (var i = 0; i < 15 && store.stats.downTotal <= 0; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(store.stats.downTotal, greaterThan(0),
        reason:
            'connect-diag stats down=${store.stats.downTotal} state=${store.connectionState} err=${store.lastError}');
    await settle(tester);

    final active = drive1.id;
    expect(store.activeServerId, active);
    Future<void> stopDrive1() async {
      final victim = ssByPort[drive1.port]!;
      victim.kill(ProcessSignal.sigterm);
      await victim.exitCode.timeout(const Duration(seconds: 5), onTimeout: () {
        victim.kill(ProcessSignal.sigkill);
        return victim.exitCode;
      });
    }

    Future<void> expectTransition(String from, String to) async {
      for (var i = 0; i < 60 && store.connectionState == from; i++) {
        expect(store.activeServerId, active);
        expect(store.selectedServerId, active);
        await tester.pump(const Duration(seconds: 1));
      }
      expect(store.connectionState, to,
          reason: 'connect-diag expected $from → $to, '
              'active=${store.activeServerId} err=${store.lastError}');
      expect(store.selectedServerId, active);
      expect(store.activeServerId, to == 'error' ? isEmpty : equals(active));
    }

    // Drive2 stays healthy. Restoring Drive1 must recover the same session
    // without a button press, and traffic must work again through that server.
    await stopDrive1();
    await expectTransition('connected', 'reconnecting');
    await startSS(drive1.port);
    await expectTransition('reconnecting', 'connected');
    expect(await tester.runAsync(() => _curlProxyRetry(mixedPort)), 204,
        reason: 'connect-diag no traffic after same-server recovery');

    // A longer outage exhausts the configured retry budget. The healthy
    // alternative can only take over after the explicit selection below.
    await stopDrive1();
    await expectTransition('connected', 'reconnecting');
    await expectTransition('reconnecting', 'error');

    // Manual recovery: pick the other server and connect again.
    final other = store.servers.firstWhere((s) => s.id != active);
    await tester.runAsync(() => store.selectServer(other.id));
    await settle(tester);
    await tester.ensureVisible(find.byKey(const Key('connect-button')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('connect-button')));
    var recovered = false;
    for (var i = 0; i < 15 && !recovered; i++) {
      await tester.pump(const Duration(seconds: 2));
      recovered = find.text('Connected').evaluate().isNotEmpty &&
          store.activeServerId == other.id;
    }
    expect(recovered, isTrue,
        reason:
            'connect-diag manual recovery state=${store.connectionState} active=${store.activeServerId} err=${store.lastError}');
    final code2 = await tester.runAsync(() => _curlProxyRetry(mixedPort)) ?? 0;
    expect(code2, 204,
        reason:
            'connect-diag curl-after-manual-recovery=$code2 state=${store.connectionState} err=${store.lastError}');
    await settle(tester);

    // Disconnect through the REAL button; cleanup verified below.
    await tester.ensureVisible(find.byKey(const Key('connect-button')));
    await settle(tester);
    await tester.tap(find.byKey(const Key('connect-button')));
    var off = false;
    for (var i = 0; i < 15 && !off; i++) {
      await tester.pump(const Duration(seconds: 2));
      off = find.text('Connected').evaluate().isEmpty;
    }
    expect(off, isTrue, reason: 'connect-diag off state=${store.connectionState} err=${store.lastError}');
  }, timeout: const Timeout(Duration(minutes: 10)));
}

Future<String> _singBox() async {
  final home = Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      Directory.systemTemp.path;
  // Flat next to connectived (TrustedBinary shipped-layout gate).
  final bin = Platform.isWindows ? 'sing-box.exe' : 'sing-box';
  final direct = '$home/.local/share/connective/lab-bin/$bin';
  if (await File(direct).exists()) return direct;
  final finder = Platform.isWindows ? 'where' : 'which';
  final res = await Process.run(finder, ['sing-box']);
  // `where` can print several paths; Process.start('') on a miss
  // fails with an opaque error far from the actual cause.
  final first = (res.stdout as String)
      .split(RegExp(r'\r?\n'))
      .map((l) => l.trim())
      .firstWhere((l) => l.isNotEmpty, orElse: () => '');
  if (first.isEmpty) {
    throw StateError('connect-diag sing-box not found (lab-bin or PATH)');
  }
  return first;
}

Future<int> _curlProxy(int port) async {
  final client = HttpClient();
  try {
    client.findProxy = (_) => 'PROXY 127.0.0.1:$port';
    client.connectionTimeout = const Duration(seconds: 10);
    final req = await client.getUrl(Uri.parse(_probeUrl));
    final resp = await req.close().timeout(
        const Duration(seconds: 10));
    await resp.drain();
    return resp.statusCode;
  } catch (e) {
    // ignore: avoid_print
    print('connect-diag curlerr $e');
    return 0;
  } finally {
    client.close(force: true);
  }
}

/// Allow for the local proxy starting up. A dead core fails every attempt.
Future<int> _curlProxyRetry(int port) async {
  var code = 0;
  for (var attempt = 0; attempt < 5 && code != 204; attempt++) {
    if (attempt > 0) {
      await Future.delayed(const Duration(seconds: 1));
    }
    code = await _curlProxy(port);
  }
  return code;
}
