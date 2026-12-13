import 'dart:async';

import 'package:connective/models/connection_state.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Manual-only regression: there is no AUTO selection anywhere in
/// the store. Selecting 'auto' is refused without touching the
/// backend, toggling Connect with nothing picked sends nothing, and
/// a picked server is exactly what Connect sends. A legacy
/// 'degraded' state string must never read as connected.
class _FakeClient extends BackendClient {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final calls = <(String, Map<String, dynamic>?)>[];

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

  test('legacy degraded state never reports connected', () async {
    store.applyEvent({
      'type': 'event.state',
      'payload': {'from': 'connected', 'to': 'degraded', 'server': 's1'},
    });
    expect(ConnectionStates.isConnected(store.connectionState), isFalse);
  });
}
