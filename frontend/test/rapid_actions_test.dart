import 'dart:async';

import 'package:connective/models/server.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter_test/flutter_test.dart';

class _Client extends BackendClient {
  final calls = <(String, Map<String, dynamic>)>[];
  final delayed = <String, Completer<dynamic>>{};
  Completer<dynamic> hold(String method) =>
      delayed[method] = Completer<dynamic>();
  List<Map<String, dynamic>> sent(String method) => [
        for (final (name, value) in calls)
          if (name == method) value
      ];

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async {
    calls.add((method, payload ?? {}));
    return delayed.remove(method)?.future ?? payload;
  }

  @override
  bool get isConnected => true;
  @override
  Stream<Map<String, dynamic>> get events => const Stream.empty();
  @override
  Future<void> connect(String address) async {}
  @override
  Future<void> close() async {}
  @override
  Future<void> dispose() async {}
}

void main() {
  late AppStore store;
  late _Client client;
  const checks = [
    {'url': 'https://example.org/', 'marker': 'news'}
  ];
  void event(String name, Map<String, dynamic> data) =>
      store.applyEvent({'type': 'event.$name', 'payload': data});
  void state(String to, [String id = 'a']) =>
      event('state', {'to': to, 'server': id});
  Future<void> flush() => Future<void>.delayed(Duration.zero);
  setUp(() {
    client = _Client();
    store = AppStore()
      ..client = client
      ..selectedServerId = 'a'
      ..connectionState = 'disconnected'
      ..servers = [
        Server.fromJson({
          'id': 'a',
          'latencyMs': 38,
          'health': 'healthy',
          'downloadBps': 123
        })
      ];
  });
  tearDown(() => store.dispose());

  test('rapid app assignment edits keep other rows and general settings intact',
      () async {
    store.settings = store.settings
        .copyWith(perAppServers: true, appRoutes: {'music': 'b', 'chat': 'c'});
    final gate = client.hold('settings.update');
    final pending = [
      store.setAppServer('music', null),
      store.setAppServer('chat', null),
      store.updateSettings(store.settings.copyWith(mtu: 1400)),
      for (var i = 0; i < 50; i++) store.setAppServer('org.Example.App', 's$i'),
      store.setAppServer('browser', 'z'),
    ];
    await flush();
    gate.complete(client.sent('settings.update').single);
    await Future.wait(pending);
    expect(
        store.settings.appRoutes, {'org.Example.App': 's49', 'browser': 'z'});
    expect(store.settings.mtu, 1400);
    expect(store.settings.perAppServers, isTrue);
  });

  test(
      'selection bursts skip intermediate servers and dial only the final choice',
      () async {
    final gate = client.hold('servers.select');
    final first = store.connectToServer('a');
    for (var i = 0; i < 100; i++) {
      store.connectToServer('row$i');
    }
    expect(client.calls, hasLength(1));
    gate.complete({'serverId': 'a'});
    await first;
    expect(client.sent('servers.select').map((e) => e['serverId']),
        ['a', 'row99']);
    expect(client.sent('connection.connect').single['serverId'], 'row99');
    expect(store.selectedServerId, 'row99');
    expect(store.connectionActionPending, isFalse);
  });

  for (final stage in [
    'connecting',
    'starting-core',
    'initializing-tun',
    'applying-routing',
    'reconnecting'
  ]) {
    test(
        'switch at $stage waits for both replies, including a late cancellation error',
        () async {
      final dial = client.hold('connection.connect');
      final stop = client.hold('connection.disconnect');
      final pending = store.toggleConnection();
      state(stage);
      for (var i = 0; i < 80; i++) {
        store.connectToServer(i.isEven ? 'b' : 'c');
      }
      expect(client.sent('connection.disconnect'), hasLength(1));
      state('disconnected');
      stop.complete();
      await flush();
      expect(client.sent('connection.connect'), hasLength(1));
      dial.completeError(Exception('context canceled'));
      await pending;
      expect(client.sent('connection.connect').map((e) => e['serverId']),
          ['a', 'c']);
      expect(store.selectedServerId, 'c');
      expect(store.lastError, isNull);
      expect(store.logs, isEmpty);
      expect(store.connectionActionPending, isFalse);
    });
  }

  test('cancel a rebuild while disconnecting; later taps cannot redial',
      () async {
    state('connected');
    final stop = client.hold('connection.disconnect');
    final pending = store.reconnectToApply();
    state('disconnecting');
    store.connectToServer('b');
    for (var i = 0; i < 50; i++) {
      store.toggleConnection();
    }
    state('disconnected');
    stop.complete();
    await pending;
    expect(client.calls.map((e) => e.$1), ['connection.disconnect']);
    expect(store.activeServerId, isEmpty);
    await store.connectToServer('b');
    expect(client.sent('connection.connect').single['serverId'], 'b');
  });

  test('late successful connect after Stop is torn down', () async {
    final dial = client.hold('connection.connect');
    final pending = store.toggleConnection();
    store.toggleConnection();
    await flush();
    state('connected');
    dial.complete({'state': 'connected'});
    await pending;
    expect(client.sent('connection.disconnect'), hasLength(2));
    expect(client.sent('connection.connect'), hasLength(1));
  });

  test(
      'older state and list snapshots cannot roll back a connection or a measurement',
      () async {
    final old = client.hold('state.get');
    final list = client.hold('servers.list');
    final pending = store.refreshAll();
    await store.selectServer('b');
    state('connected', 'b');
    old.complete({'state': 'disconnected', 'selectedServer': 'a'});
    await flush();
    event('health', {'serverId': 'a', 'latencyMs': 42});
    list.complete([
      {'id': 'a', 'latencyMs': 5}
    ]);
    await pending;
    expect(store.connectionState, 'connected');
    expect(store.activeServerId, 'b');
    expect(store.selectedServerId, 'b');
    expect(store.servers.single.latencyMs, 42);
  });

  test(
      'stop and redo immediately despite delayed starts, stops, errors and events',
      () async {
    final start = client.hold('servers.test');
    final stop = client.hold('servers.cancelTest');
    final old = store.testDownload(['a']);
    final id = client.sent('servers.test').single['runId'];
    final stopping = store.cancelTests();
    expect(store.testingServers, isEmpty);
    final next = store.testServices(['a'], checks);
    expect(store.testingServices, isTrue);
    expect(client.sent('servers.cancelTest'), isEmpty);
    start.completeError(Exception('obsolete failure'));
    await Future.wait([old, next]);
    final current = client.sent('servers.test').last['runId'];
    expect(current, isNot(id));
    expect(client.sent('servers.cancelTest').single['runId'], id);
    stop.completeError(Exception('late failure'));
    await stopping;
    for (final name in ['service', 'health', 'testSnapshot', 'testsDone']) {
      event(name, {
        'runId': id,
        'serverId': 'a',
        'latencyMs': -1,
        'checks': [],
        'servers': []
      });
    }
    expect(store.lastError, isNull);
    expect(store.testingServers, {'a'});
    expect(store.serviceResults, isEmpty);
    event('service', {
      'runId': current,
      'serverId': 'a',
      'checks': [
        {'state': 'matched', 'ms': 15, 'status': 200}
      ]
    });
    event('testsDone', {'runId': current});
    expect(store.serviceResults['a']!.single['state'], 'matched');
    expect(store.testingServices, isFalse);
    expect(store.servers.single.latencyMs, 38);
    expect(store.servers.single.downloadBps, 123);
    expect(store.servers.single.health, 'healthy');
  });

  test('stopping a queued replacement cancels the actual in-flight run',
      () async {
    final gate = client.hold('servers.test');
    final first = store.testDownload(['a']);
    final queued = store.testServices(['a'], checks);
    final stop = store.cancelTests();
    expect(client.sent('servers.cancelTest'), isEmpty);
    gate.complete({});
    await Future.wait([first, queued, stop]);
    final id = client.sent('servers.test').single['runId'];
    expect(client.sent('servers.cancelTest').single['runId'], id);
    expect(store.testingServers, isEmpty);
  });

  test('300 mixed test starts, repeated stops and one final retry', () async {
    final pending = <Future<void>>[];
    for (var i = 0; i < 300; i++) {
      pending.add(switch (i % 3) {
        0 => store.testServers(['a']),
        1 => store.testDownload(['a']),
        _ => store.testServices(['a'], checks)
      });
      pending.add(store.cancelTests());
      pending.add(store.cancelTests());
    }
    pending.add(store.testServers(['a']));
    await Future.wait(pending);
    final sent = client.sent('servers.test');
    final current = sent.last['runId'];
    expect(sent, hasLength(2));
    expect(client.sent('servers.cancelTest'), hasLength(1));
    expect(client.sent('servers.cancelTest').map((e) => e['runId']),
        isNot(contains(current)));
    event('testsDone', {'runId': sent.first['runId']});
    expect(store.testingServers, {'a'});
    event('health', {'runId': current, 'serverId': 'a', 'latencyMs': 24});
    event('testsDone', {'runId': current});
    expect(store.testingServers, isEmpty);
    expect(store.servers.single.latencyMs, 24);
  });
}
