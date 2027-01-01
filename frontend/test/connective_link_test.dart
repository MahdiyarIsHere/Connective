import 'dart:async';
import 'dart:io';

import 'package:connective/services/connective_link.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final records = {
    'servers': [
      {'name': 'نمونه', 'id': 'test'}
    ],
    'subscriptions': [
      {'url': 'https://example.com/sub'}
    ],
    'settings': {'theme': 'light'},
    'selectedServer': 'test',
  };

  Future<LinkSender?> start(
      {Duration lifetime = const Duration(minutes: 2)}) async {
    final addresses = await LinkSender.addresses();
    if (addresses.isEmpty) {
      markTestSkipped('Needs a private IPv4 interface');
      return null;
    }
    final sender =
        await LinkSender.start(addresses.first, records, lifetime: lifetime);
    addTearDown(sender.close);
    return sender;
  }

  test('Link rejects ordinary QR text and non-LAN endpoints', () async {
    for (final invalid in ['https://example.com', '1234', '0' * 36, 'Z' * 36]) {
      expect(() => LinkCode.parse(invalid), throwsFormatException);
    }
    await expectLater(LinkSender.start(InternetAddress.loopbackIPv4, records),
        throwsFormatException);
  });

  test('QR and typed code pair once; approval transfers records only',
      () async {
    final sender = await start();
    if (sender == null) return;
    final code = sender.code;
    expect(code.manual.split(' '), hasLength(9));
    expect(LinkCode.parse(code.manual.toLowerCase().replaceAll(' ', '-')).qr,
        code.qr);
    var arrived = false;
    final response =
        LinkCode.parse(code.qr).receive().whenComplete(() => arrived = true);
    expect(await sender.peer, code.ip.address);
    expect(arrived, isFalse);
    sender.approve();
    expect(await response, {
      'servers': records['servers'],
      'subscriptions': records['subscriptions']
    });
    expect(await sender.done, isTrue);
    await expectLater(code.receive(), throwsA(isA<SocketException>()));
  });

  test('Malformed request is discarded, valid request can still be declined',
      () async {
    final sender = await start();
    if (sender == null) return;
    final socket = await Socket.connect(sender.code.ip, sender.code.port);
    socket.add([0, 0, 0, 80]);
    await socket.flush();
    await socket.drain<void>();
    socket.destroy();
    final declined = expectLater(sender.code.receive(), throwsA(anything));
    expect(await sender.peer, isNotNull);
    sender.close();
    await declined;
    expect(await sender.done, isFalse);
  });

  test('Leaving the receiver during approval ends the transfer on both sides',
      () async {
    final sender = await start();
    if (sender == null) return;
    final cancel = Completer<void>();
    final stopped = expectLater(
        sender.code.receive(cancel: cancel.future), throwsA(anything));
    expect(await sender.peer, isNotNull);
    cancel.complete();
    await stopped;
    expect(await sender.done.timeout(const Duration(seconds: 3)), isFalse);
  });

  test('An unused code expires', () async {
    final sender = await start(lifetime: const Duration(milliseconds: 50));
    if (sender == null) return;
    expect(await sender.done, isFalse);
    expect(await sender.peer, isNull);
    await expectLater(sender.code.receive(), throwsA(isA<SocketException>()));
  });
}
