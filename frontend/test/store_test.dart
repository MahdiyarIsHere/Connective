@Tags(['lab'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connective/state/app_store.dart';
import 'package:connective/services/backup.dart';
import 'package:flutter_test/flutter_test.dart';

import 'lab.dart';

/// Store-level integration: every IPC method the UI uses, against the
/// real backend. No mocks.
void main() {
  late Lab lab;
  late AppStore store;

  setUp(() async {
    lab = Lab();
    await lab.start();
    store = AppStore();
    await store.boot(lab.sock);
  });

  tearDown(() async {
    store.dispose();
    await lab.stop();
  });

  Future<void> seedServers() async {
    await store.addSubscription('Lab', 'http://127.0.0.1:${lab.subPort}/sub');
    await store.updateSubscriptions();
  }

  test('settings round-trip', () async {
    expect(store.settings.mixedPort, isNonZero);
    await store.updateSettings(store.settings.copyWith(testConcurrency: 7));
    expect(store.settings.testConcurrency, 7);
  });

  test('manual imports persist as a batch without changing the pinned server',
      () async {
    await seedServers();
    final selected = store.servers.first.id;
    expect(await store.selectServer(selected), isTrue);
    const first = 'trojan://a@one.test:443#One';
    const second = 'trojan://b@two.test:443#Two';
    expect(await store.importServers('$first\n$second $first\ninvalid'),
        (added: 2, duplicates: 1, invalid: 1));
    expect(await store.importServers(first),
        (added: 0, duplicates: 1, invalid: 0));
    await store.refreshAll();
    expect(
        store.servers
            .where((s) => s.subscriptionId.isEmpty)
            .map((s) => s.displayName),
        unorderedEquals(['One', 'Two']));
    expect(store.selectedServerId, selected);
    expect(store.activeServerId, isEmpty);
  });

  test(
      'offline backup preserves disabled subscriptions, selection and full server records',
      () async {
    await seedServers();
    final sub = store.subscriptions.single;
    await store.client.call('subscriptions.edit',
        {'id': sub.id, 'enabled': false, 'updateIntervalMin': 77});
    final manual = await store.client.call('servers.add', {
      'server': {
        'name': 'Manual',
        'address': '127.0.0.1',
        'protocol': 'socks',
        'port': 1234,
        'alpn': 'h2',
        'tags': ['lab'],
        'favorite': true
      }
    });
    await store.selectServer(manual['id']);
    final doc = await Backup.snapshot(store);
    final n = (doc['servers'] as List).length;
    await store.removeSubscription(sub.id);
    await store.removeServer(manual['id']);
    await Backup.restore(store, doc, replace: true);
    expect(store.selectedServer?.name, 'Manual');
    expect(store.subscriptions.single.enabled, false);
    expect(store.servers, hasLength(n));
    await Backup.restore(store, doc, replace: false);
    expect(store.servers, hasLength(n));
    final after = await Backup.snapshot(store);
    final saved = after['servers'].firstWhere((s) => s['name'] == 'Manual');
    expect(saved['tags'], ['lab']);
    expect(saved['alpn'], 'h2');
    expect(saved['favorite'], true);
    expect(
        after['subscriptions'].single['updateInterval'], 77 * 60 * 1000000000);
    await expectLater(
        Backup.restore(
            store,
            {
              ...doc,
              'servers': [
                ...doc['servers'],
                {'id': 'invalid'}
              ]
            },
            replace: true),
        throwsA(anything));
    expect(await Backup.snapshot(store), after);
  });

  test('subscription add + update + list', () async {
    await store.addSubscription('Lab', 'http://127.0.0.1:${lab.subPort}/sub');
    expect(store.subscriptions, hasLength(1));
    await store.updateSubscriptions();
    expect(store.servers, hasLength(2));
    final sub = store.subscriptions.first;
    expect(sub.traffic.hasLimit, isTrue);
    expect(sub.traffic.total, 100);
  });

  test('server test produces real latency', () async {
    await seedServers();
    await store.updateSettings(store.settings.copyWith(
      connectionTestUrl: 'http://127.0.0.1:${lab.subPort}/sub',
    ));
    await store.testServers();
    for (var i = 0; i < 40 && store.testingServers.isNotEmpty; i++) {
      await Future.delayed(const Duration(milliseconds: 250));
    }
    expect(store.testingServers, isEmpty);
    expect(store.servers.every((s) => s.latencyMs >= 0), isTrue);
  });

  test(
      'interrupt live verification and switch repeatedly to the last tapped server',
      () async {
    if (skipIfHostTunPolluted(lab)) return;
    await seedServers();
    final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => probe.close(force: true));
    final hit = Completer<void>();
    final release = Completer<void>();
    probe.listen((request) async {
      if (!hit.isCompleted) {
        hit.complete();
        await release.future;
      }
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
    });
    await store.updateSettings(store.settings.copyWith(
      tunEnabled: false,
      killSwitch: false,
      mixedPort: lab.mixedPort,
      clashApiPort: lab.clashPort,
      corePath: lab.singBox,
      healthIntervalSec: 30,
      connectionTestUrl: 'http://127.0.0.1:${probe.port}/generate_204',
    ));
    expect(store.lastError, isNull);
    final a = store.servers.first, b = store.servers.last;
    Future<void> verify(String id, int port) async {
      final state = await store.client.call('state.get');
      expect(state['state'], 'connected', reason: store.lastError);
      expect(state['server'], id);
      expect(state['selectedServer'], id);
      expect(store.selectedServerId, id);
      expect(store.activeServerId, id);
      expect(store.connectionState, 'connected');
      final core =
          jsonDecode(await File('${lab.dataDir}/core.json').readAsString());
      final outbound = (core['outbounds'] as List)
          .singleWhere((e) => e['type'] == 'shadowsocks');
      expect(outbound['server_port'], port);
    }

    final first = store.connectToServer(a.id);
    try {
      await hit.future.timeout(const Duration(seconds: 10));
      for (var i = 0; i < 31; i++) {
        store.connectToServer(i.isEven ? b.id : a.id);
      }
      await first.timeout(const Duration(seconds: 8));
    } finally {
      release.complete();
    }
    await verify(b.id, b.port);
    for (var i = 0; i < 3; i++) {
      final target = i.isEven ? a : b;
      final other = i.isEven ? b : a;
      await Future.wait([
        store.connectToServer(target.id),
        store.toggleConnection(),
        store.connectToServer(other.id),
        store.connectToServer(target.id)
      ]);
      await verify(target.id, target.port);
    }
    await Future.wait(List.generate(25, (_) => store.toggleConnection()));
    expect((await store.client.call('state.get'))['state'], 'disconnected');
    expect(store.connectionState, 'disconnected');
    expect(store.activeServerId, isEmpty);
    expect(await File('${lab.dataDir}/core.json').exists(), isFalse);
    expect(store.lastError, isNull);
  }, timeout: const Timeout(Duration(minutes: 1)));

  test(
      'real service requests survive immediate restarts without changing the live proxy',
      () async {
    if (skipIfHostTunPolluted(lab)) return;
    await seedServers();
    await store.updateSettings(store.settings.copyWith(
      tunEnabled: false,
      killSwitch: false,
      mixedPort: lab.mixedPort,
      clashApiPort: lab.clashPort,
      corePath: lab.singBox,
      healthIntervalSec: 30,
      connectionTestUrl: 'http://127.0.0.1:${lab.subPort}/sub',
    ));
    final ids = store.servers.map((s) => s.id).toList();
    await store.connectToServer(ids.first);
    expect(store.connectionState, 'connected', reason: store.lastError);
    final before = await store.client.call('servers.list');
    final core = File('${lab.dataDir}/core.json');
    final started = await core.lastModified();
    const checks = [
      {'url': 'http://service.connective.test/sub', 'marker': 'ss://'},
      {'url': 'http://service.connective.test/missing'},
    ];
    for (var i = 0; i < 25; i++) {
      await store.testServices(ids, checks);
      await Future.wait([store.cancelTests(), store.testServices(ids, checks)]);
    }
    await store.cancelTests();
    final done = store.client.events.firstWhere((e) =>
        e['type'] == 'event.testsDone' &&
        !store.testingServices &&
        store.serviceResults.length == ids.length);
    await store.testServices(ids, checks);
    expect(store.lastError, isNull);
    await done.timeout(const Duration(seconds: 12));
    for (final id in ids) {
      final results = store.serviceResults[id]!;
      expect(results.map((e) => e['status']), [200, 404]);
      expect(results.map((e) => e['state']), ['response', 'http']);
    }
    expect(await store.client.call('servers.list'), before);
    expect(await core.lastModified(), started);
    expect(store.activeServerId, ids.first);
    expect(store.selectedServerId, ids.first);
    expect((await store.client.call('state.get'))['state'], 'connected');
    await store.toggleConnection();
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('failed test allows manual connect and a 502 outage recovers in place',
      () async {
    if (skipIfHostTunPolluted(lab)) return;
    await seedServers();
    final probe = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => probe.close(force: true));
    var healthy = false;
    probe.listen((request) {
      request.response.statusCode =
          healthy ? HttpStatus.noContent : HttpStatus.badGateway;
      request.response.close();
    });
    await store.updateSettings(store.settings.copyWith(
      tunEnabled: false,
      killSwitch: false,
      mixedPort: lab.mixedPort,
      clashApiPort: lab.clashPort,
      corePath: lab.singBox,
      healthIntervalSec: 5,
      connectionTestUrl: 'http://127.0.0.1:${probe.port}/generate_204',
    ));
    expect(store.lastError, isNull);
    final id = store.servers.first.id;
    final done =
        store.client.events.firstWhere((e) => e['type'] == 'event.testsDone');
    await store.testServers([id]);
    await done.timeout(const Duration(seconds: 15));
    expect(store.servers.firstWhere((s) => s.id == id).health, 'unhealthy');

    healthy = true;
    await store.connectToServer(id);
    await store.refreshAll();
    expect(store.connectionState, 'connected', reason: store.lastError);
    expect(store.activeServerId, id);

    // Require a direct reconnecting -> connected transition. A teardown,
    // fresh core startup or switch would emit different state events.
    Future<void> expectNextState(String state) async {
      final event = await store.client.events
          .firstWhere((e) => e['type'] == 'event.state')
          .timeout(const Duration(seconds: 25));
      expect(event['payload']['to'], state);
      expect(event['payload']['server'], id);
      expect(store.connectionState, state);
      expect(store.activeServerId, id);
    }

    healthy = false;
    await expectNextState('reconnecting');
    healthy = true;
    await expectNextState('connected');
    await store.toggleConnection();
    await store.refreshAll();
    expect(store.connectionState, 'disconnected');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('server import / duplicate / export / remove', () async {
    await seedServers();
    const link =
        'vless://11111111-2222-4333-8444-555555555555@10.9.9.9:443?encryption=none#Imp';
    await store.importServer(link);
    expect(store.servers.any((s) => s.address == '10.9.9.9'), isTrue);
    final imp = store.servers.firstWhere((s) => s.address == '10.9.9.9');
    await store.duplicateServer(imp.id);
    expect(store.servers.where((s) => s.address == '10.9.9.9').length, 2);
    final exported = await store.exportServer(imp.id);
    expect(exported, startsWith('vless://'));
    await store.removeServer(imp.id);
    expect(store.servers.any((s) => s.id == imp.id), isFalse);
    // Subscription-owned servers are protected.
    final owned = store.servers.first;
    store.lastError = null;
    await store.removeServer(owned.id);
    expect(store.lastError, isNotNull);
    expect(store.servers.any((s) => s.id == owned.id), isTrue);
  });

  test('subscription edit + ui state', () async {
    await seedServers();
    final id = store.subscriptions.first.id;
    await store.editSubscription(id, name: 'Renamed', enabled: false);
    expect(store.subscriptions.first.name, 'Renamed');
    expect(store.subscriptions.first.enabled, isFalse);
    store.subscriptionExpanded[id] = false;
    store.persistUi();
    await Future.delayed(const Duration(milliseconds: 800));
    final raw = await store.client.call('ui.get');
    expect((raw as Map)['expandedSubs'][id], isFalse);
  });

  test('connect + traffic + disconnect', () async {
    if (skipIfHostTunPolluted(lab)) return;
    await seedServers();
    await store.updateSettings(store.settings.copyWith(
      tunEnabled: false,
      killSwitch: false,
      mixedPort: lab.mixedPort,
      clashApiPort: lab.clashPort,
      corePath: lab.singBox,
      healthIntervalSec: 30,
      // Hermetic probe: verify against the lab endpoint, not
      // external generate_204 (unreachable externals reset the
      // state to disconnected though the tunnel is up).
      connectionTestUrl: 'http://127.0.0.1:${lab.subPort}/sub',
    ));
    // Manual-only: pin a server before connecting (no AUTO target).
    final first = store.servers.first;
    expect(await store.selectServer(first.id), isTrue);
    await store.toggleConnection();
    // Poll instead of one fixed wait: core start + outbound
    // verification legitimately takes >5s on slow CI runners.
    for (var i = 0; i < 30 && store.connectionState != 'connected'; i++) {
      await Future.delayed(const Duration(seconds: 2));
      await store.refreshAll();
    }
    var diag = '';
    if (store.connectionState != 'connected') {
      // Surface the daemon's own reason in CI annotations (raw logs
      // are not API-readable; the reporter greps these lines).
      // Print alone is suppressed by the compact reporter in a full
      // suite run, so carry it in the expect reason instead.
      try {
        await store.refreshLogs();
      } catch (_) {}
      final lines = [
        for (final e in store.logs)
          if (e.message.contains('verification failed') ||
              e.message.contains('no working path'))
            e.message,
      ];
      final first = lines.isEmpty ? '' : lines.first;
      diag = 'connect-diag state=${store.connectionState} '
          'err=${store.lastError} '
          '${first.length > 350 ? first.substring(0, 350) : first}';
    }
    expect(store.connectionState, 'connected', reason: diag);
    expect(store.activeServerId, first.id,
        reason: 'manual connect must stay on the picked server');
    await store.refreshAll();
    // Real traffic through the live core is covered by stats ticks;
    // poll once for cumulative totals.
    final stats = await store.client.call('stats.get') as Map<String, dynamic>;
    expect(stats['connected'], isTrue,
        reason:
            'connect-diag stats state=${store.connectionState} err=${store.lastError}');
    await store.toggleConnection();
    var off = false;
    for (var i = 0; i < 10 && !off; i++) {
      await Future.delayed(const Duration(seconds: 3));
      await store.refreshAll();
      off = store.connectionState == 'disconnected';
    }
    expect(store.connectionState, 'disconnected',
        reason:
            'connect-diag off state=${store.connectionState} err=${store.lastError}');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('logs flow and clear', () async {
    await store.refreshLogs();
    expect(store.logs, isNotEmpty);
    await store.clearLogs();
    expect(store.logs, isEmpty);
  });

  test('subscription failures preserve working data', () async {
    await seedServers();
    expect(store.servers, hasLength(2));
    // Unreachable URL.
    store.lastError = null;
    await store.addSubscription('Bad', 'http://127.0.0.1:1/sub');
    await store.updateSubscriptions('__nonexistent__');
    await store.updateSubscriptions(
        store.subscriptions.firstWhere((s) => s.name == 'Bad').id);
    expect(store.lastError, isNotNull);
    expect(store.servers, hasLength(2));
    // Malformed import links are rejected with friendly errors.
    store.lastError = null;
    await store.importServer('not-a-link-at-all');
    expect(store.lastError, isNotNull);
    expect(store.servers, hasLength(2));
    store.lastError = null;
    await store.importServer('wireguard://key@host:1234#W');
    expect(store.lastError, isNotNull);
    expect(store.servers, hasLength(2));
    // Cleanup the bad sub.
    await store.removeSubscription(
        store.subscriptions.firstWhere((s) => s.name == 'Bad').id);
    expect(store.servers, hasLength(2));
    // Garbage and empty bodies fail gracefully, preserving data.
    await store.addSubscription(
        'Garbage', 'http://127.0.0.1:${lab.subPort}/sub?mode=garbage');
    final gid = store.subscriptions.firstWhere((s) => s.name == 'Garbage').id;
    store.lastError = null;
    await store.updateSubscriptions(gid);
    expect(store.lastError, isNotNull);
    expect(store.servers, hasLength(2));
    await store.removeSubscription(gid);
    await store.addSubscription(
        'Empty', 'http://127.0.0.1:${lab.subPort}/sub?mode=empty');
    final eid = store.subscriptions.firstWhere((s) => s.name == 'Empty').id;
    store.lastError = null;
    await store.updateSubscriptions(eid);
    expect(store.lastError, isNotNull);
    expect(store.servers, hasLength(2));
    await store.removeSubscription(eid);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('backend death marks stale, reconnect recovers', () async {
    await seedServers();
    expect(store.backendAlive, isTrue);
    // SIGKILL this test's daemon by exact PID (never pattern-match).
    Process.killPid(lab.daemonPid!);
    await Future.delayed(const Duration(seconds: 1));
    await store.refreshAll();
    expect(store.backendAlive, isFalse);
    expect(store.lastError, isNotNull);
    // Restart the daemon on the same HOME (persisted state reloads).
    final d = await Process.start(lab.daemonBin, [], environment: {
      'HOME': lab.dir.path,
      'CONNECTIVE_DATA_DIR': lab.dataDir,
    });
    try {
      for (var i = 0; i < 30; i++) {
        await Future.delayed(const Duration(milliseconds: 300));
        await store.reconnect();
        if (store.backendAlive) break;
      }
      expect(store.backendAlive, isTrue);
      expect(store.servers, hasLength(2));
    } finally {
      d.kill(ProcessSignal.sigterm);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  // Autostart toggle honesty (bug43): the switch must reflect the OS
  // outcome — on success the registration exists, on failure the
  // state stays off AND lastError says why (never silently flipped).
  test('launch-on-login reflects OS outcome or surfaces failure', () async {
    final before = store.launchOnLogin;
    await store.setLaunchOnLogin(!before);
    if (store.launchOnLogin != before) {
      expect(store.launchOnLogin, !before);
    } else {
      expect(store.lastError, isNotNull,
          reason: 'failed registration must surface an error, not silence');
    }
  });
}
