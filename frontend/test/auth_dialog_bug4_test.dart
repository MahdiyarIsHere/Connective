import 'dart:async';

import 'package:connective/main.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Legacy daemons must never cause an in-app administrator password prompt.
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

  testWidgets(
      'Legacy elevation request shows guidance without a password dialog',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 1024));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(ConnectiveApp(store: store));
    await pumpFrames(tester);

    client.errorFor = Exception('elevation password required');
    unawaited(store.toggleConnection());
    await pumpFrames(tester);

    expect(tester.takeException(), isNull);
    expect(store.lastError, contains('Restart Connective'));
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byWidgetPredicate((w) => w is EditableText && w.obscureText),
        findsNothing);
  });
}
