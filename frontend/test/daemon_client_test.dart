import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connective/services/daemon_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late String path;
  late DaemonClient client;
  late List<Socket> peers;
  late Completer<Socket> replacement;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('ipc');
    path = '${dir.path}${Platform.pathSeparator}d.sock';
    final server = await ServerSocket.bind(
        InternetAddress(path, type: InternetAddressType.unix), 0);
    peers = [];
    replacement = Completer<Socket>();
    server.listen((peer) {
      peers.add(peer);
      if (peers.length == 2) replacement.complete(peer);
    });
    client = DaemonClient();
    addTearDown(() async {
      await client.dispose();
      await server.close();
      for (final peer in peers) {
        peer.destroy();
      }
      await dir.delete(recursive: true);
    });
  });

  test('closing mid-dial cannot leave a socket attached', () async {
    final connecting = client.connect(path);
    final failed = expectLater(connecting, throwsStateError);
    await client.close();
    await failed;
    expect(client.isConnected, isFalse);
  });

  test('replacing a socket fails old requests and keeps new replies working',
      () async {
    await client.connect(path);
    final oldReply = expectLater(
        client.call('connection.connect').timeout(const Duration(seconds: 2)),
        throwsStateError);
    await client.connect(path);
    await oldReply;
    final response = client.call('ping');
    final peer = await replacement.future;
    final line = await peer
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    peer.writeln(jsonEncode({'id': jsonDecode(line)['id'], 'payload': 'ok'}));
    expect(await response, 'ok');
  });
}
