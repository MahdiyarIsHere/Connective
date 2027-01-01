import 'dart:async';

import 'package:connective/models/connection_state.dart';
import 'package:connective/models/server.dart';
import 'package:connective/pages/dashboard_page.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/theme/connective_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Manual-only regression: there is no AUTO selection anywhere in
/// the store. Selecting 'auto' is refused without touching the
/// backend, toggling Connect with nothing picked sends nothing, and
/// a picked server is exactly what Connect sends. A legacy
/// 'degraded' state string must never read as connected.
class _FakeClient extends BackendClient {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final calls = <(String, Map<String, dynamic>?)>[];
  Map<String, dynamic>? snapshot;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;
  @override
  bool get isConnected => true;
  @override
  Future<void> connect(String address) async {}
  @override
  Future<void> close() async {}
  @override
  Future<void> dispose() async => _events.close();

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async {
    calls.add((method, payload));
    if (method == 'state.get') return snapshot;
    if (method == 'servers.import') {
      final invalid = payload?['text'] == 'invalid';
      return {
        'added': invalid ? 0 : 2,
        'duplicates': 0,
        'invalid': invalid ? 1 : 0
      };
    }
    if (method == 'servers.select') {
      return {'serverId': payload?['serverId']};
    }
    return null;
  }

  List<(String, Map<String, dynamic>?)> named(String method) =>
      calls.where((c) => c.$1 == method).toList();
}

void main() {
  late AppStore store;
  late _FakeClient client;

  setUp(() {
    store = AppStore();
    client = _FakeClient();
    store.client = client;
  });

  tearDown(() => store.dispose());

  void transition(String state) => store.applyEvent({
        'type': 'event.state',
        'payload': {'to': state, 'server': 's1'},
      });

  test('in-place recovery preserves routing until the next rebuild', () async {
    transition(ConnectionStates.connected);
    final original = store.settings;
    store.settings = original.copyWith(tunEnabled: !original.tunEnabled);
    transition(ConnectionStates.reconnecting);
    expect(store.activeServerId, 's1');
    expect(store.activeSettings, same(original));
    transition(ConnectionStates.connected);
    expect(store.routingPendingReconnect, isTrue);

    transition(ConnectionStates.reconnecting);
    client.snapshot = {'state': 'connected', 'server': 's1'};
    await store.refreshAll();
    expect(store.routingPendingReconnect, isTrue);
    transition(ConnectionStates.reconnecting);
    transition(ConnectionStates.connecting);
    transition(ConnectionStates.applyingRouting);
    transition(ConnectionStates.connected);
    expect(store.routingPendingReconnect, isFalse);
  });

  test('a recovering session can be stopped or switched manually', () async {
    client.snapshot = {'state': 'reconnecting', 'server': 's1'};
    await store.refreshAll();
    expect(store.activeServerId, 's1');
    await store.toggleConnection();
    expect(client.named('connection.disconnect'), hasLength(1));
    expect(client.named('connection.connect'), isEmpty);
    client.calls.clear();
    await store.connectToServer('s2');
    expect(client.calls.map((c) => c.$1), [
      'servers.select',
      'connection.disconnect',
      'connection.connect',
    ]);
    expect(client.calls.last.$2?['serverId'], 's2');
  });

  test('only enabled per-app routing changes require a rebuild', () {
    transition(ConnectionStates.connected);
    store.settings = store.settings.copyWith(appRoutes: {'browser': 's1'});
    expect(store.routingPendingReconnect, isFalse);
    store.settings = store.settings.copyWith(perAppServers: true);
    expect(store.routingPendingReconnect, isTrue);
    transition(ConnectionStates.connecting);
    transition(ConnectionStates.connected);
    expect(store.routingPendingReconnect, isFalse);
    store.settings = store.settings.copyWith(appRoutes: {'browser': 's2'});
    expect(store.routingPendingReconnect, isTrue);
  });

  test("selectServer('auto') is refused without a backend call", () async {
    expect(await store.selectServer('auto'), isFalse);
    expect(client.named('servers.select'), isEmpty);
    expect(store.selectedServerId, '');
    expect(store.lastError, contains('no AUTO mode'));
    expect(await store.selectServer(''), isFalse);
    expect(client.named('servers.select'), isEmpty);
  });

  test('connect with no selection sends nothing to the backend', () async {
    await store.toggleConnection();
    expect(client.named('connection.connect'), isEmpty);
    expect(store.lastError, contains('Select a server first'));
  });

  test('connect sends exactly the manually picked server', () async {
    expect(await store.selectServer('s2'), isTrue);
    expect(store.selectedServerId, 's2');
    await store.toggleConnection();
    final connects = client.named('connection.connect');
    expect(connects, hasLength(1));
    expect(connects.single.$2?['serverId'], 's2');
  });

  testWidgets('desktop failed-test row connects and shows verified status',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 1024);
    addTearDown(tester.view.reset);
    store.connectionState = ConnectionStates.disconnected;
    store.servers = [
      Server.fromJson({'id': 's1', 'name': 'Japan', 'health': 'unhealthy'}),
    ];
    await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: DashboardPage(store: store))));
    await tester.pump(const Duration(milliseconds: 500));
    final row = find.text('Test failed');
    await tester.ensureVisible(row);
    await tester.tap(row);
    await tester.pump();
    expect(client.named('connection.connect').single.$2?['serverId'], 's1');
    expect(client.named('servers.test'), isEmpty);
    expect(find.text('ACTIVE'), findsNothing);
    transition(ConnectionStates.connected);
    await tester.pump();
    expect(find.text('ACTIVE'), findsOneWidget);
    expect(row, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('desktop scopes rows and tests and accepts multiline input',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 800);
    addTearDown(tester.view.reset);
    store.applyEvent({
      'type': 'event.subscriptions',
      'payload': [
        {'id': 'sub1', 'name': 'Work'}
      ],
    });
    store.servers = [
      Server.fromJson({'id': 's1', 'name': 'Paris', 'subscriptionId': 'sub1'}),
      Server.fromJson({'id': 'm1', 'name': 'Tokyo'}),
    ];
    store.selectedServerId = 's1';
    await tester.pumpWidget(MaterialApp(
        theme: ConnectiveTheme.buildLightTheme(),
        home: Scaffold(body: DashboardPage(store: store))));
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
      await settle();
    }

    await settle();
    expect(find.text('Work'), findsOneWidget);
    expect(find.text('Tokyo'), findsNothing);
    final tests = find.byKey(const Key('dash-test-all'));
    await tap(tests);
    await tap(find.text('Real delay test'));
    expect(client.named('servers.test').single.$2?['serverIds'], ['s1']);
    await tap(tests);
    await tester.enterText(find.byKey(const Key('dash-search')), 'Paris');
    await settle();
    await tap(find.byKey(const Key('manual-servers-tab')));
    expect(find.text('Work'), findsNothing);
    expect(find.text('Tokyo'), findsOneWidget);
    expect(find.byKey(const Key('dash-add-subscription')), findsNothing);
    await tap(tests);
    await tap(find.text('Download speed test'));
    expect(client.named('servers.test').last.$2?['serverIds'], ['m1']);
    await tap(tests);
    await tap(find.byKey(const Key('manual-add')));
    await tap(find.text('Write/paste manually'));
    final input = find.byKey(const Key('manual-server-links'));
    final submit = find.byKey(const Key('manual-import-submit'));
    await tester.enterText(input, 'invalid');
    await tap(submit);
    expect(find.textContaining('No valid server links'), findsOneWidget);
    const links = 'trojan://a@one.test:443\ntrojan://b@two.test:443';
    await tester.enterText(input, links);
    await tap(submit);
    expect(input, findsNothing);
    expect(find.text('Added 2 servers'), findsOneWidget);
    expect(client.named('servers.import').last.$2?['text'], links);
    expect(client.named('servers.list'), hasLength(1));
    expect(client.named('servers.select'), isEmpty);
    expect(client.named('connection.connect'), isEmpty);
    expect(store.selectedServerId, 's1');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('legacy degraded state never reports connected', () async {
    store.applyEvent({
      'type': 'event.state',
      'payload': {'from': 'connected', 'to': 'degraded', 'server': 's1'},
    });
    expect(ConnectionStates.isConnected(store.connectionState), isFalse);
  });
}
