import 'dart:async';

import 'package:connective/main.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Bug 4 regression test: when a connect attempt hits the daemon's
/// "elevation password required" error, the app must show the auth
/// dialog. Before the fix, the dialog was shown with the app State's
/// own context (above MaterialApp), crashed on
/// MaterialLocalizations.of, and Connect hung forever.
class _FakeClient extends BackendClient {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  Object? errorFor; // thrown by connection.connect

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
    if (method == 'connection.connect' && errorFor != null) {
      throw errorFor!;
    }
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
    store.selectedServerId = 's1';
  });

  tearDown(() {
    store.dispose();
  });

  Future<void> pumpFrames(WidgetTester tester, [int n = 8]) async {
    for (var i = 0; i < n; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('Bug 4: auth dialog appears on elevation demand, no crash',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ConnectiveApp(store: store));
    await pumpFrames(tester);

    client.errorFor = Exception('elevation password required');
    unawaited(store.toggleConnection());
    await pumpFrames(tester);

    expect(tester.takeException(), isNull);
    expect(store.authRequired, isTrue);
    expect(find.text('Administrator permission'), findsOneWidget);
    expect(find.text('Unlock'), findsOneWidget);
  });

  testWidgets('Bug 4: cancelling the auth dialog ends the prompt visibly',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ConnectiveApp(store: store));
    await pumpFrames(tester);

    client.errorFor = Exception('elevation password required');
    unawaited(store.toggleConnection());
    await pumpFrames(tester);
    expect(find.text('Administrator permission'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await pumpFrames(tester);

    expect(tester.takeException(), isNull);
    expect(find.text('Administrator permission'), findsNothing);
    expect(store.authRequired, isFalse);
    expect(store.lastError, contains('Administrator permission'));
  });

  testWidgets(
      'outside tap dismisses permission without retrying the connection',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ConnectiveApp(store: store));
    await pumpFrames(tester);
    client.errorFor = Exception('elevation password required');
    unawaited(store.toggleConnection());
    await pumpFrames(tester);
    expect(find.text('Administrator permission'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await pumpFrames(tester);
    expect(store.authRequired, isFalse);
    expect(store.consumeAuthRetry(), isNull);
    expect(find.text('Administrator permission'), findsNothing);
  });

  test('tray menu always offers Show app / Connect|Disconnect / Exit', () {
    var shown = 0, toggled = 0, exited = 0;
    final items = buildTrayMenuItems(
      connected: false,
      onShowApp: () => shown++,
      onToggleConnection: () => toggled++,
      onExit: () => exited++,
    );
    final labels = items.map((i) => i.label).toList();
    expect(labels, containsAll(<String>['Show app', 'Connect', 'Exit']));
    expect(labels.indexOf('Show app'), lessThan(labels.indexOf('Connect')));
    expect(labels.indexOf('Connect'), lessThan(labels.indexOf('Exit')));
    expect(items.map((i) => i.key),
        containsAll(<String>['show_app', 'toggle_connection', 'exit_app']));
    // Callbacks fire through the tray_manager onClick signature.
    for (final item in items) {
      item.onClick?.call(item);
    }
    expect(shown, 1);
    expect(toggled, 1);
    expect(exited, 1);

    final connectedItems = buildTrayMenuItems(
      connected: true,
      onShowApp: () {},
      onToggleConnection: () {},
      onExit: () {},
    );
    expect(connectedItems.map((i) => i.label),
        containsAll(<String>['Show app', 'Disconnect', 'Exit']));
  });
}
