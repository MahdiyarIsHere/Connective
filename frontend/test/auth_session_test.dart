import 'dart:async';
import 'dart:io';

import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/theme/connective_theme.dart';
import 'package:connective/widgets/sudo_setting.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeClient extends BackendClient {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  Object? errorFor; // thrown by the next guarded call
  Object? selectError; // thrown by servers.select only
  final methods = <String>[];
  String? address;
  bool connected = true;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;
  @override
  bool get isConnected => connected;
  @override
  Future<void> connect(String address) async {
    this.address = address;
    connected = true;
  }

  @override
  Future<void> close() async {}
  @override
  Future<void> dispose() async => _events.close();

  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async {
    methods.add(method);
    if (method == 'servers.select' && selectError != null) {
      throw selectError!;
    }
    if (method == 'settings.update') {
      return payload; // echo the applied document, like the daemon
    }
    if (errorFor != null) throw errorFor!;
    if (method == 'auth.remember') {
      return payload?['password'] == ' test value ';
    }
    if (method == 'auth.forget') return payload == null;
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

  test('Retry after a failed launch uses the original socket', () async {
    client.connected = false;
    store.backendStartupFailed('test.sock', 'Startup failed');
    store.ensureBackend = () async => true;
    await store.reconnect();
    expect(store.backendAlive, isTrue);
    expect(client.address, 'test.sock');
    expect(store.lastError, isNull);
  });

  testWidgets('Sudo consent, rejection, save, and both removal controls',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        theme: ConnectiveTheme.buildLightTheme(),
        home: Scaffold(body: SudoSetting(store))));
    final box = find.byKey(const Key('remember-sudo'));
    final delete = find.byKey(const Key('delete-sudo'));
    expect(tester.widget<Checkbox>(box).value, false);
    expect(tester.widget<TextButton>(delete).onPressed, isNull);
    await tester.tap(box);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).obscureText, true);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(client.methods, isEmpty);
    for (final removal in [delete, box]) {
      await tester.tap(box);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'wrong');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(store.sudoEnabled, false);
      expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
          isEmpty);
      await tester.enterText(find.byType(TextField), ' test value ');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(tester.widget<Checkbox>(box).value, true);
      await tester.tap(removal);
      await tester.pumpAndSettle();
      expect(store.sudoStored, false);
      expect(client.methods.last, 'auth.forget');
    }
  }, skip: !Platform.isLinux);

  test('a stop during selection drops the pending switch and connect',
      () async {
    await Future.wait([
      store.connectToServer('first'),
      store.connectToServer('second'),
      store.toggleConnection()
    ]);
    expect(store.selectedServerId, 'first');
    expect(client.methods, ['servers.select']);
    expect(store.connectionActionPending, isFalse);
  });

  test('repeated identical row taps send one selection and one connect',
      () async {
    await Future.wait(
        List.generate(100, (_) => store.connectToServer('first')));
    expect(store.selectedServerId, 'first');
    expect(client.methods, ['servers.select', 'connection.connect']);
  });

  test('network profile applies MTU and sort without replacing selection',
      () async {
    await store.applyProfile({
      ...store.settings.toJson(),
      'mtu': 1360,
      'sort': 'stable',
      'connect': true,
    });
    expect(store.settings.mtu, 1360);
    expect(store.serverSort, 'stable');
    expect(store.selectedServerId, 's1');
    expect(client.methods, ['settings.update']);
  });

  test('Declined system elevation leaves a visible error and never retries',
      () async {
    client.errorFor =
        Exception('helper: no output (elevation prompt declined?)');
    await store.toggleConnection();
    expect(store.lastError, contains('Administrator permission'));
    expect(client.methods.where((m) => m.startsWith('auth.')), isEmpty);
    expect(
        client.methods.where((m) => m == 'connection.connect'), hasLength(1));
  });

  test('failed select aborts connectToServer (no previous-server connect)',
      () async {
    client.selectError = Exception('server "new-id" not found');
    store.selectedServerId = 'prev-id';
    await store.connectToServer('new-id');
    expect(client.methods, isNot(contains('connection.connect')));
    expect(client.methods, isNot(contains('connection.disconnect')));
    expect(store.lastError, isNotNull);
  });

  test('concurrent settings writes both land (queue + rebase)', () async {
    // Both writes are built from the SAME base snapshot: without
    // serialization+rebase the second full-document write would
    // silently revert the first one's field.
    final f1 = store.updateSettings(store.settings.copyWith(mixedPort: 1111));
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
}
