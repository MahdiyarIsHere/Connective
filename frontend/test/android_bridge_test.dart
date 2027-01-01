import 'dart:async';

import 'package:connective/services/android_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Consent fake: prepare says "required", requestConsent emits the
/// verdict on the events stream like the Kotlin side does.
class _ConsentBridge extends AndroidBridge {
  _ConsentBridge(this.grant);
  final bool grant;
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  var consentRequested = false;

  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  Future<Map<String, dynamic>> vpnPrepare() async =>
      {'granted': false, 'consentRequired': true};

  @override
  Future<void> requestVpnConsent() async {
    consentRequested = true;
    scheduleMicrotask(() => _events.add({
          'type': 'event.vpnConsent',
          'payload': {'granted': grant},
        }));
  }
}

/// Android transport tests: framing, timeouts, error mapping.
/// The native side is mocked at the channel level; no device needed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methods = MethodChannel('connective/backend');

  final calls = <MethodCall>[];
  var failNext = false;

  setUp(() {
    calls.clear();
    failNext = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methods, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'backend.ping':
          return {'version': '1'};
        case 'backend.call':
          final args = Map<String, dynamic>.from(call.arguments as Map);
          final method = args['method'] as String;
          if (failNext) return {'error': 'boom'};
          if (method == 'state.get') {
            return {
              'payload': {'state': 'disconnected', 'selectedServer': ''}
            };
          }
          return {'payload': null};
        case 'vpn.prepare':
          return {'granted': true, 'consentRequired': false};
        default:
          return null;
      }
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(methods, null);
  });

  test('connect attaches, call forwards method vocabulary', () async {
    final bridge = AndroidBridge();
    expect(bridge.isConnected, isFalse);
    await bridge.connect('android');
    expect(bridge.isConnected, isTrue);
    final out = await bridge.call('state.get');
    expect((out as Map)['state'], 'disconnected');
    final last = calls.last;
    expect(last.method, 'backend.call');
    final args = Map<String, dynamic>.from(last.arguments as Map);
    expect(args['method'], 'state.get');
    await bridge.dispose();
  });

  test('backend errors surface as exceptions, never fake success', () async {
    final bridge = AndroidBridge();
    await bridge.connect('android');
    failNext = true;
    expect(() => bridge.call('state.get'), throwsException);
    await bridge.dispose();
  });

  test('call before connect fails loudly', () async {
    final bridge = AndroidBridge();
    expect(() => bridge.call('state.get'), throwsStateError);
  });

  test('connection.connect checks consent first (already granted)', () async {
    final bridge = AndroidBridge();
    await bridge.connect('android');
    calls.clear();
    await bridge.call('connection.connect', {'serverId': 's1'});
    final methods = calls.map((c) => c.method).toList();
    expect(methods, contains('vpn.prepare'));
    expect(methods, contains('backend.call'));
    expect(methods.indexOf('vpn.prepare'),
        lessThan(methods.indexOf('backend.call')));
    await bridge.dispose();
  });

  test('connection.connect requests consent when required', () async {
    final bridge = _ConsentBridge(true);
    await bridge.connect('android');
    calls.clear();
    await bridge.call('connection.connect', {'serverId': 's1'});
    expect(bridge.consentRequested, isTrue);
    expect(calls.map((c) => c.method), contains('backend.call'));
    await bridge.dispose();
  });

  test('denied consent aborts connect before backend.call', () async {
    final bridge = _ConsentBridge(false);
    await bridge.connect('android');
    calls.clear();
    await expectLater(
      () => bridge.call('connection.connect', {'serverId': 's1'}),
      throwsException,
    );
    expect(calls.map((c) => c.method), isNot(contains('backend.call')));
    await bridge.dispose();
  });

  test('late VPN approval cannot dispatch a cancelled connection', () async {
    final bridge = _ConsentBridge(true);
    await bridge.connect('android');
    final first = bridge.call('connection.connect', {'serverId': 'old'});
    await bridge.call('connection.disconnect');
    await first;
    await bridge.call('connection.connect', {'serverId': 'new'});
    final sent = calls
        .where((c) => c.method == 'backend.call')
        .map((c) => c.arguments as Map)
        .toList();
    expect(sent.map((a) => a['method']),
        ['connection.disconnect', 'connection.connect']);
    expect(sent.last['payload']['serverId'], 'new');
    await bridge.dispose();
  });

  test('vpn.prepare returns consent state', () async {
    final bridge = AndroidBridge();
    final prep = await bridge.vpnPrepare();
    expect(prep['granted'], isTrue);
  });
}
