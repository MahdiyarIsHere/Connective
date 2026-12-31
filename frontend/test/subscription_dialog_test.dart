import 'dart:async';

import 'package:connective/main.dart';
import 'package:connective/models/subscription.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Fake backend that accepts everything except `subscriptions.add`, which
/// fails like a daemon-side rejection. Used to prove the add dialog keeps
/// itself open and reports the failure instead of silently popping.
class _FailingAddClient extends BackendClient {
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  int addCalls = 0;
  Map<String, dynamic>? edit;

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
    if (method == 'subscriptions.add') {
      addCalls++;
      throw Exception('daemon said no');
    }
    if (method == 'subscriptions.list') return const <dynamic>[];
    if (method == 'subscriptions.edit') edit = payload;
    if (method == 'servers.list') return const <dynamic>[];
    return null;
  }
}

void main() {
  testWidgets('edit on a subscription header saves that subscription',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final client = _FailingAddClient();
    final store = AppStore()
      ..client = client
      ..subscriptions = const [
        Subscription(id: 'a', name: 'First', url: 'https://example.com/a'),
        Subscription(id: 'b', name: 'Second', url: 'https://example.com/b'),
      ];
    addTearDown(store.dispose);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await tester.pump(const Duration(seconds: 1));
    final edit = find.byKey(const Key('dash-sub-edit-b'));
    await tester.ensureVisible(edit);
    await tester.tap(edit);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Edit subscription'), findsOneWidget);
    expect(find.text('https://example.com/b'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'New name');
    final interval =
        find.widgetWithText(TextField, 'Refresh interval (minutes)');
    await tester.enterText(interval, '525601');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pump();
    expect(find.text('Use 0–525600 minutes.'), findsOneWidget);
    expect(client.edit, isNull);
    await tester.enterText(interval, '90');
    await tester.enterText(
        find.widgetWithText(TextField, 'User-Agent'), 'Connective-Lab');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pump();
    expect(client.edit, {
      'id': 'b',
      'name': 'New name',
      'url': 'https://example.com/b',
      'enabled': true,
      'updateIntervalMin': 90,
      'userAgent': 'Connective-Lab',
    });
    expect(client.addCalls, 0);
  });

  testWidgets('failed add keeps the dialog open and shows the error',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final client = _FailingAddClient();
    final store = AppStore()..client = client;
    addTearDown(store.dispose);

    await tester.pumpWidget(ConnectiveApp(store: store));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    final add = find.byKey(const Key('dash-add-subscription'));
    expect(add, findsOneWidget);
    await tester.tap(add);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Add subscription'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Lab');
    await tester.enterText(
        find.widgetWithText(TextField, 'Subscription URL (https://…)'),
        'https://provider.example/sub#fragment');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    // The backend rejected the add and nothing was persisted locally.
    expect(client.addCalls, 1);
    expect(store.subscriptions, isEmpty);

    // The dialog stayed open and explains the failure; Save is usable
    // again so the user can retry.
    expect(find.text('Add subscription'), findsOneWidget);
    final errorLine = find.byKey(const Key('subscription-dialog-error'));
    expect(errorLine, findsOneWidget);
    expect(tester.widget<Text>(errorLine).data, 'daemon said no');
    final save =
        tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Save'));
    expect(save.onPressed, isNotNull);
  });
}
