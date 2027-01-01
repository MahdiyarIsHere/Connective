import 'dart:async';

import 'package:connective/l10n/app_localizations.dart';
import 'package:connective/models/server.dart';
import 'package:connective/services/android_bridge.dart';
import 'package:connective/services/backend_client.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/widgets/settings_sections.dart';
import 'package:connective/widgets/setup.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _manual = 'trojan://secret@server.example:443#Test';
const _sub = 'https://provider.example/sub?key=private';
const _servers = [
  {'id': 'one', 'name': 'First server'},
  {'id': 'two', 'name': 'Second server'},
  {'id': 'info', 'name': '20 Days - 10GB'}
];

class _Desktop extends BackendClient {
  Completer<void>? fetch;
  final calls = <(String, Map<String, dynamic>)>[];
  List<Map<String, dynamic>> sent(String name) => [
        for (final c in calls)
          if (c.$1 == name) c.$2
      ];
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
  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) async {
    calls.add((method, payload ?? {}));
    if (method == 'subscriptions.add') await fetch?.future;
    return switch (method) {
      'apps.list' => [
          {'name': 'Reader', 'id': 'reader'}
        ],
      'apps.hosts' => ['reader.example'],
      'servers.list' => _servers,
      'servers.import' => {'added': 1, 'duplicates': 0, 'invalid': 0},
      'subscriptions.add' => throw Exception('Initial fetch failed'),
      'subscriptions.list' => [
          {'id': 'saved', 'url': _sub, 'lastError': 'offline'}
        ],
      _ => payload,
    };
  }
}

class _Phone extends _Desktop implements AndroidBridge {
  @override
  Future<Map<Object?, Object?>> installInfo() async => {'sdk': 34};
  @override
  Future<List<Map<String, dynamic>>> installedApps() async => [
        {'label': 'Reader', 'packageName': 'org.Example.Reader'},
      ];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> tap(WidgetTester t, Finder item) async {
  await t.ensureVisible(item);
  await t.pumpAndSettle();
  await t.tap(item);
  await t.pumpAndSettle();
}

void main() {
  for (final mobile in [false, true]) {
    final size = mobile ? const Size(340, 640) : const Size(1280, 800);
    final app = mobile ? 'org.Example.Reader' : 'reader';
    late AppStore store;
    late _Desktop client;
    Future<void> load(WidgetTester t,
        {bool welcome = false, String locale = 'en'}) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = size;
      addTearDown(t.view.reset);
      client = mobile ? _Phone() : _Desktop();
      store = AppStore()
        ..client = client
        ..servers = _servers.map(Server.fromJson).toList()
        ..selectedServerId = 'one';
      addTearDown(store.dispose);
      await t.pumpWidget(MaterialApp(
          locale: Locale(locale),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: SetupGate(
              store: store,
              welcome: welcome,
              child: Scaffold(
                  body: SingleChildScrollView(
                      child:
                          SettingsSections(store: store, mobile: mobile))))));
      await t.pumpAndSettle();
    }

    testWidgets(
        '$size setup previews imports, hides tokens and reports saved subscriptions with failed fetches',
        (t) async {
      await load(t, welcome: true);
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async => call.method == 'Clipboard.getData'
              ? {'text': '$_manual\n$_sub\nhttps://skip.example/token'}
              : null);
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tap(t, find.text('In another VPN app'));
      for (final name in [
        'Happ',
        'V2Box',
        'Karing',
        'Hiddify',
        'v2rayN / v2rayNG'
      ]) {
        expect(find.text(name), findsOneWidget);
      }
      await tap(t, find.text('Another app'));
      await tap(t, find.text('Paste links'));
      expect(find.text('Review your import'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(client.calls, isEmpty);
      await tap(t, find.text('https://skip.example'));
      await tap(t, find.text('Import selected'));
      expect(client.sent('servers.import').single['text'], _manual);
      expect(client.sent('subscriptions.add').single['url'], _sub);
      expect(find.textContaining('need a refresh'), findsOneWidget);
      await tap(t, find.text('Done'));
      expect(find.text('Per-app servers'), findsOneWidget);
      expect(client.sent('connection.connect'), isEmpty);
    });

    testWidgets('$size repeated import taps and stopping a batch during fetch',
        (t) async {
      await load(t, welcome: true);
      final messenger = t.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async => call.method == 'Clipboard.getData'
              ? {'text': '$_sub\nhttps://skip.example/token'}
              : null);
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tap(t, find.text('In another VPN app'));
      await tap(t, find.text('Another app'));
      await tap(t, find.text('Paste links'));
      final gate = client.fetch = Completer<void>();
      final button = find.text('Import selected');
      await t.ensureVisible(button);
      await t.pumpAndSettle();
      for (var i = 0; i < 8; i++) {
        await t.tap(button);
      }
      await t.pump();
      await t.tap(find.text('Stop after this item'));
      await t.pump();
      gate.complete();
      await t.pumpAndSettle();
      expect(client.sent('subscriptions.add').single['url'], _sub);
      expect(find.textContaining('Subscriptions skipped: 1'), findsOneWidget);
      expect(find.textContaining('need a refresh'), findsOneWidget);
    });

    testWidgets(
        '$size Link rejects a bad code, Back goes to welcome and skip opens settings',
        (t) async {
      await load(t, welcome: true);
      await tap(t, find.text('Connective Link'));
      await t.enterText(find.byType(TextField), '1234');
      await tap(t, find.text('Use code'));
      expect(find.textContaining('9 groups'), findsOneWidget);
      await t.pageBack();
      await t.pumpAndSettle();
      await tap(t, find.text('Start fresh'));
      await tap(t, find.text('Link devices & import'));
      await tap(t, find.text('Connective Link'));
      expect(find.text('Send'), findsOneWidget);
      await tap(t, find.text('Receive'));
      expect(find.text('Use code'), findsOneWidget);
      expect(client.calls, isEmpty);
    });

    testWidgets('$size Persian welcome and Link', (t) async {
      await load(t, welcome: true, locale: 'fa');
      expect(find.text('به کانکتیو خوش آمدید'), findsOneWidget);
      await tap(t, find.text('Connective Link'));
      expect(find.text('دریافت نمایه‌ها'), findsOneWidget);
      await tap(t, find.text('استفاده از کد'));
      expect(find.textContaining('۹ گروه'), findsOneWidget);
    });

    testWidgets(
        '$size opt in, find app, assign, disable and remove without changing default',
        (t) async {
      await load(t);
      await tap(t, find.text('Per-app servers'));
      expect(find.text('Add app'), findsNothing);
      await tap(t, find.text('Assign servers to apps'));
      await tap(t, find.text('Add app'));
      await t.enterText(
          find.descendant(
              of: find.byType(Dialog), matching: find.byType(TextField)),
          'READ');
      await t.pumpAndSettle();
      await tap(t, find.text('Reader'));
      expect(find.text('20 Days - 10GB'), findsNothing);
      await tap(t, find.text('Second server'));
      expect(store.settings.appRoutes, {app: 'two'});
      await tap(t, find.text('Assign servers to apps'));
      expect(find.text('Off · Second server'), findsOneWidget);
      await tap(t, find.byTooltip('Use default server'));
      expect(store.settings.appRoutes, isEmpty);
      expect(store.selectedServerId, 'one');
    });

    testWidgets(
        '$size leaving a comparison stops its checks and allows immediate retry',
        (t) async {
      await load(t);
      await tap(t, find.text('Server testing'));
      for (var i = 0; i < 3; i++) {
        await tap(t, find.text('Test apps & websites'));
        await tap(t, find.text('GitHub'));
        await tap(t, find.text('Run checks'));
        expect(store.testingServices, isTrue);
        await t.pageBack();
        await t.pumpAndSettle();
        expect(store.testingServices, isFalse);
        expect(client.sent('servers.cancelTest')[i]['runId'],
            client.sent('servers.test')[i]['runId']);
      }
    });

    testWidgets(
        '$size test app host + URL, stop, retry and select a server explicitly',
        (t) async {
      await load(t);
      await tap(t, find.text('Server testing'));
      await tap(t, find.text('Test apps & websites'));
      expect(find.text('Compare 2 servers'), findsOneWidget);
      await tap(t, find.text('Choose an app'));
      await tap(t, find.text('Reader'));
      expect(client.sent('apps.hosts').single['app'], app);
      await tap(t, find.text('reader.example'));
      await t.enterText(find.byType(TextField).first, 'example.org/status');
      await t.enterText(find.byType(TextField).last, 'Ready');
      await tap(t, find.text('Run checks'));
      final first = client.sent('servers.test').single;
      expect(first['serverIds'], ['one', 'two']);
      expect(first['checks'], [
        {'url': 'https://reader.example/', 'marker': ''},
        {'url': 'https://example.org/status', 'marker': 'Ready'}
      ]);
      await tap(t, find.text('Stop'));
      await tap(t, find.text('Run again'));
      final run = client.sent('servers.test').last['runId'];
      expect(run, isNot(first['runId']));
      expect(client.sent('servers.cancelTest').single['runId'], first['runId']);
      store.applyEvent({
        'type': 'event.service',
        'payload': {
          'serverId': 'two',
          'runId': run,
          'checks': [
            {'state': 'response', 'status': 200, 'ms': 22},
            {'state': 'matched', 'status': 200, 'ms': 35}
          ]
        }
      });
      store.applyEvent({
        'type': 'event.testsDone',
        'payload': {'runId': run}
      });
      await t.pumpAndSettle();
      await t.scrollUntilVisible(find.textContaining('Text matched'), 150,
          scrollable: find.byType(Scrollable).first);
      expect(find.textContaining('Unverified response'), findsOneWidget);
      expect(store.selectedServerId, 'one');
      await tap(t, find.text('Select'));
      expect(store.selectedServerId, 'two');
      expect(client.sent('connection.connect'), isEmpty);
    });
  }
}
