import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:connective/models/server.dart';
import 'package:connective/models/settings.dart';
import 'package:connective/models/stats.dart';
import 'package:connective/models/subscription.dart';
import 'package:connective/services/backup.dart';
import 'package:connective/services/diagnostics.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/state/insights.dart';
import 'package:connective/pages/tools_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const server = Server(
      id: 'a',
      name: 'A',
      address: 'example.com',
      port: 443,
      protocol: 'vless',
      latencyMs: 60,
      health: 'healthy');
  test('Fastest uses relatively low results and skips failures', () {
    final store = AppStore()..serverFilter = 'fastest';
    addTearDown(store.dispose);
    final rows = store.applyServerView([
      server.copyWith(health: 'unhealthy', latencyMs: 1),
      server.copyWith(latencyMs: -1),
      server,
      server.copyWith(latencyMs: 45)
    ]);
    expect(rows.map((s) => s.latencyMs), [45, 60]);
  });
  test('Drops penalize stable ranking, jitter affects gaming', () {
    final h = Insights();
    final other = server.copyWith(id: 'b');
    for (final ms in [10, 110]) {
      h.sample('a', ok: true, ms: ms);
      h.sample('b', ok: true, ms: 60);
    }
    expect(h.score(server, 'gaming')!, lessThan(h.score(other, 'gaming')!));
    h.sample('b', ok: false, drop: true);
    expect(h.score(server, 'stable')!, greaterThan(h.score(other, 'stable')!));
  });
  test('Repeated stats and counter resets never double count', () {
    final h = Insights();
    for (final n in [0, 50, 50, 0, 20]) {
      h.traffic(
          server, TrafficStats(connected: true, downTotal: n, durationMs: n));
    }
    expect(h.group('traffic').values.single['down'], 70);
    expect(h.group('traffic').values.single['sessions'], 2);
  });
  test('Recent connections persist in order and respect retention and clear',
      () async {
    SharedPreferences.setMockInitialValues({
      'insights.v1': jsonEncode({
        'recent': {'old': 0}
      })
    });
    final h = Insights();
    await h.load();
    for (final id in ['a', 'b', 'a']) {
      h.transition('connecting', 'connected', id);
    }
    h.transition('connecting', 'error', 'c');
    h.dispose();
    final store = AppStore()..serverFilter = 'recent';
    addTearDown(store.dispose);
    await store.insights.load();
    expect(store.recentServerIds, ['a', 'b']);
    final servers = [
      server.copyWith(id: 'b'),
      server,
      server.copyWith(id: 'c')
    ];
    expect(store.applyServerView(servers).map((s) => s.id), ['a', 'b']);
    store.insights.clear();
    expect(store.applyServerView(servers), isEmpty);
  });
  test('A drop counts against the active server when selection changed', () {
    final store = AppStore()
      ..selectedServerId = 'b'
      ..notificationsEnabled = false;
    addTearDown(store.dispose);
    store.applyEvent({
      'type': 'event.state',
      'payload': {'to': 'connected', 'server': 'a'}
    });
    store.applyEvent({
      'type': 'event.state',
      'payload': {'to': 'reconnecting'}
    });
    expect(store.insights.group('samples').keys, ['a']);
    expect(store.insights.score(server, 'stable'), lessThan(50));
  });
  test('Reminders fire once per threshold and reset on renewal', () {
    final h = Insights();
    final now = DateTime(2026);
    Subscription plan(int used) => Subscription(
        id: 'a',
        name: 'Plan',
        url: '',
        traffic: TrafficInfo(
            total: 100,
            download: used,
            hasLimit: true,
            hasExp: true,
            expire: now.add(const Duration(days: 5))));
    expect(h.reminders(plan(81), now), hasLength(2));
    expect(h.reminders(plan(85), now), isEmpty);
    expect(h.reminders(plan(91), now), hasLength(1));
    expect(h.reminders(plan(0), now), isEmpty);
    expect(h.reminders(plan(81), now), hasLength(1));
  });
  test('App bypass precedes domain rules with suffix boundaries', () {
    const s = AppSettings(
        splitMode: 'bypass',
        splitApps: ['app'],
        domainRules: ['proxy x.example.com', 'direct example.com']);
    expect(previewRoute(s, 'x.example.com', 'app'), startsWith('Direct'));
    expect(previewRoute(s, 'x.example.com', ''), startsWith('VPN'));
    expect(previewRoute(s, 'y.example.com', ''), startsWith('Direct'));
    expect(previewRoute(s, 'notexample.com', ''), startsWith('VPN'));
  });
  test('Backup authenticates before opening and preserves server attributes',
      () async {
    final doc = {
      'servers': [
        {
          'alpn': 'h2',
          'tags': ['a']
        }
      ],
      'subscriptions': [],
      'settings': {}
    };
    const pass = 'round trip test';
    final sealed = await Backup.seal(doc, pass);
    expect(await Backup.open(sealed, pass), doc);
    sealed.last ^= 1;
    await expectLater(Backup.open(sealed, pass), throwsA(anything));
  }, timeout: const Timeout(Duration(minutes: 2)));
  test('Malformed history is dropped without losing lock or valid settings',
      () async {
    SharedPreferences.setMockInitialValues({
      'appLock': true,
      'insights.v1': jsonEncode({
        'days': 7,
        'timeline': [
          [999999999999999999, 'bad'],
          null
        ],
        'traffic': {'x': false},
        'profiles': {'wifi': 1},
        'samples': {
          'a': [
            [null]
          ]
        }
      })
    });
    final h = Insights();
    addTearDown(h.dispose);
    await h.load();
    expect(h.days, 7);
    expect(h.flag('lock'), isTrue);
    expect(h.timeline, isEmpty);
    for (final k in ['profiles', 'samples', 'traffic']) {
      expect(h.group(k), isEmpty);
    }
  });
  test('Traffic uses calendar days and skips totals from before attachment',
      () {
    final h = Insights();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    h.traffic(server,
        const TrafficStats(connected: true, downTotal: 4096, durationMs: 12000),
        at: today.subtract(const Duration(seconds: 1)));
    expect(h.group('traffic').values.single['down'], 0);
    h.traffic(server,
        const TrafficStats(connected: true, downTotal: 4112, durationMs: 13000),
        at: today);
    h.set('days', 1);
    expect(h.group('traffic').values.single['down'], 16);
  });
  test('Reminder markers and last successful path survive restart', () async {
    SharedPreferences.setMockInitialValues({});
    final h = Insights();
    await h.load();
    const sub = Subscription(
        id: 's',
        name: 'Plan',
        url: '',
        traffic: TrafficInfo(download: 91, total: 100, hasLimit: true));
    h.transition('connecting', 'connected', 'a', path: 'wifi · TUN');
    expect(h.reminders(sub, DateTime.now()), hasLength(1));
    h.dispose();
    final loaded = Insights();
    addTearDown(loaded.dispose);
    await loaded.load();
    expect(loaded.reminders(sub, DateTime.now()), isEmpty);
    expect(loaded.value('lastPath'), 'wifi · TUN');
  });
  testWidgets('Tools fit a narrow phone with a selected server',
      (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = AppStore()
      ..servers = [server]
      ..selectedServerId = 'a';
    addTearDown(store.dispose);
    await tester.pumpWidget(MaterialApp(home: ToolsPage(store)));
    await tester.tap(find.text('Domain rules & route preview'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'example.com');
    await tester.pumpAndSettle();
    expect(find.text('VPN · Default route'), findsOneWidget);
  });
}
