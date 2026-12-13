import 'dart:async';

import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Session-elevation flow, no backend: a fake client replays the exact
/// daemon error strings. Verifies the auth-required marker opens the
/// password prompt path instead of an error banner, that a rejected
/// password keeps the prompt open, and that a cached password clears
/// the prompt. The daemon-side behavior (sudo validation, helper
/// wiring) is covered by the Go tests and the lab IPC checks.
class _FakeClient extends BackendClient {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  Object? errorFor; // thrown by the next guarded call
  Object? authSetError; // thrown by auth.set
  Object? selectError; // thrown by servers.select only
  bool authAccepted = false;
  final methods = <String>[];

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
  Future<dynamic> call(String method,
      [Map<String, dynamic>? payload]) async {
    methods.add(method);
    if (method == 'servers.select' && selectError != null) {
      throw selectError!;
    }
    if (method == 'auth.set') {
      if (authSetError != null) throw authSetError!;
      authAccepted = true;
      return {'ok': true};
    }
    if (method == 'settings.update') {
      return payload; // echo the applied document, like the daemon
    }
    if (errorFor != null) throw errorFor!;
    return null;
  }
}

void main() {
  late AppStore store;
  late _FakeClient client;

  setUp(() {
    store = AppStore();
    client = _FakeClient();
    store.client = client;
    // Manual-only: toggles below need a picked server to reach the
    // (fake) backend at all.
    store.selectedServerId = 's1';
  });

  tearDown(() => store.dispose());

  test('auth-required marker flips authRequired without a banner',
      () async {
    client.errorFor =
        Exception('could not connect to x: auth: elevation password required');
    await store.toggleConnection();
    expect(store.authRequired, isTrue);
    expect(store.authCached, isFalse);
    expect(store.lastError, isNull);
  });

  test('accepted password caches the session and clears the prompt',
      () async {
    store.authRequired = true;
    final ok = await store.provideAuthPassword('hunter2');
    expect(ok, isTrue);
    expect(client.authAccepted, isTrue);
    expect(store.authCached, isTrue);
    expect(store.authRequired, isFalse);
  });

  test('rejected password keeps the prompt open', () async {
    store.authRequired = true;
    client.authSetError = Exception('auth: password rejected');
    final ok = await store.provideAuthPassword('wrong');
    expect(ok, isFalse);
    expect(store.authCached, isFalse);
    expect(store.authRequired, isTrue);
    expect(store.lastError, isNull);
  });

  test('dismissing the prompt explains the block', () async {
    store.authRequired = true;
    store.dismissAuthPrompt();
    expect(store.authRequired, isFalse);
    expect(store.lastError, contains('Administrator permission'));
  });

  test('successful toggle leaves NO stale auth retry behind', () async {
    await store.toggleConnection();
    expect(client.methods, contains('connection.connect'));
    // The old code armed _pendingAuthRetry at entry and never
    // cleared it on success: the next unrelated unlock replayed a
    // toggle against the then-live tunnel.
    expect(store.consumeAuthRetry(), isNull);
  });

  test('elevation-interrupted toggle keeps a retry that re-runs it',
      () async {
    client.errorFor = Exception('elevation password required');
    await store.toggleConnection();
    expect(store.authRequired, isTrue);
    final retry = store.consumeAuthRetry();
    expect(retry, isNotNull);
    client.errorFor = null;
    client.methods.clear();
    store.authRequired = false;
    await retry!();
    expect(client.methods, contains('connection.connect'));
    expect(store.consumeAuthRetry(), isNull);
  });

  test('failed select aborts connectToServer (no previous-server connect)',
      () async {
    client.selectError = Exception('server "new-id" not found');
    store.selectedServerId = 'prev-id';
    await store.connectToServer('new-id');
    expect(client.methods, isNot(contains('connection.connect')));
    expect(client.methods, isNot(contains('connection.disconnect')));
    expect(store.consumeAuthRetry(), isNull);
  });

  test('concurrent settings writes both land (queue + rebase)', () async {
    // Both writes are built from the SAME base snapshot: without
    // serialization+rebase the second full-document write would
    // silently revert the first one's field.
    final f1 =
        store.updateSettings(store.settings.copyWith(mixedPort: 1111));
    final f2 =
        store.updateSettings(store.settings.copyWith(testConcurrency: 9));
    await Future.wait([f1, f2]);
    expect(store.settings.mixedPort, 1111);
    expect(store.settings.testConcurrency, 9);
  });

  test('failed testServers clears spinners', () async {
    client.errorFor = Exception('socket gone');
    store.testingServers.add('s1');
    await store.testServers(['s1']);
    expect(store.testingServers, isEmpty);
  });

  test('clearAuthPassword drops the cached flag even if the call fails',
      () async {
    store.authCached = true;
    client.errorFor = Exception('socket gone');
    await store.clearAuthPassword();
    expect(store.authCached, isFalse);
  });
}
