import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';

// A local, one-use capability. The code carries the private IPv4 endpoint
// and 128 random bits, so no discovery service or short PIN verifier is
// needed. Never include it in logs, analytics or a web URL.
const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
const _prefix = 'connective:link:1:';
const _limit = 8 * 1024 * 1024;
const _timeout = Duration(seconds: 15);
final _cipher = AesGcm.with128bits();
final _rng = Random.secure();
List<int> _random(int n) => List.generate(n, (_) => _rng.nextInt(256));

bool _local(InternetAddress ip) {
  final b = ip.rawAddress;
  return b.length == 4 &&
      (b[0] == 10 ||
          b[0] == 192 && b[1] == 168 ||
          b[0] == 172 && b[1] >= 16 && b[1] <= 31);
}

class LinkCode {
  LinkCode._(this.ip, this.port, this._key);
  final InternetAddress ip;
  final int port;
  final List<int> _key;
  String get qr => '$_prefix$manual';
  String get manual {
    var n = BigInt.zero;
    for (final b in [...ip.rawAddress, port >> 8, port & 255, ..._key]) {
      n = (n << 8) | BigInt.from(b);
    }
    return [
      for (var i = 35; i >= 0; i--)
        _alphabet[((n >> (i * 5)) & BigInt.from(31)).toInt()]
    ].join().replaceAllMapped(RegExp('.{4}'), (m) => '${m[0]} ').trim();
  }

  factory LinkCode.parse(String input) {
    final code = input
        .trim()
        .replaceFirst(RegExp('^$_prefix'), '')
        .toUpperCase()
        .replaceAll(RegExp(r'[\s-]'), '')
        .replaceAll('O', '0')
        .replaceAll(RegExp('[IL]'), '1');
    if (code.length != 36) throw const FormatException();
    var n = BigInt.zero;
    for (final c in code.split('')) {
      final v = _alphabet.indexOf(c);
      if (v < 0) throw const FormatException();
      n = (n << 5) | BigInt.from(v);
    }
    if (n.bitLength > 176) throw const FormatException();
    final b = Uint8List.fromList([
      for (var i = 21; i >= 0; i--) ((n >> (i * 8)) & BigInt.from(255)).toInt()
    ]);
    final ip = InternetAddress.fromRawAddress(b.sublist(0, 4));
    final port = b[4] * 256 + b[5];
    if (!_local(ip) || port < 1024) throw const FormatException();
    return LinkCode._(ip, port, b.sublist(6));
  }

  // Separate request and response keys and bind both to the same challenge.
  Future<SecretKey> _derive(String role) =>
      Hkdf(hmac: Hmac.sha256(), outputLength: 16).deriveKey(
          secretKey: SecretKey(_key),
          info: utf8.encode('Connective Link 1/$role'));
  Future<List<int>> _seal(
          String role, List<int> challenge, List<int> body) async =>
      (await _cipher.encrypt(body,
              secretKey: await _derive(role), aad: challenge))
          .concatenation();
  Future<List<int>> _open(
          String role, List<int> challenge, List<int> body) async =>
      _cipher.decrypt(
          SecretBox.fromConcatenation(body, nonceLength: 12, macLength: 16),
          secretKey: await _derive(role),
          aad: challenge);

  Future<Map<String, dynamic>> receive({Future<void>? cancel}) async {
    final socket =
        await Socket.connect(ip, port, timeout: const Duration(seconds: 6));
    cancel?.then((_) => socket.destroy());
    try {
      final lines = StreamIterator(_frames(socket, [16, _limit + 28]));
      final challenge = await _read(lines);
      if (challenge.length != 16) throw const FormatException();
      await _send(socket, await _seal('request', challenge, []));
      final body = await _open('records', challenge,
          await _read(lines, wait: const Duration(seconds: 60)));
      final data = jsonDecode(utf8.decode(body));
      if (data is! Map<String, dynamic> ||
          data['servers'] is! List ||
          data['subscriptions'] is! List) {
        throw const FormatException();
      }
      // Confirm delivery to the preview screen only. Import is a separate
      // local decision and never needs to leave the receiving device.
      await _send(socket, await _seal('received', challenge, []));
      await socket.close().timeout(_timeout);
      return {
        'servers': data['servers'],
        'subscriptions': data['subscriptions']
      };
    } finally {
      socket.destroy();
    }
  }
}

// Messages use a four-byte length prefix and a hard cap before allocation.
Stream<Uint8List> _frames(Stream<List<int>> stream, List<int> limits) async* {
  final bytes = BytesBuilder(copy: false);
  var size = 4, header = true, index = 0;
  await for (final chunk in stream) {
    var offset = 0;
    while (offset < chunk.length) {
      final end = min(offset + size - bytes.length, chunk.length);
      bytes.add(chunk.sublist(offset, end));
      offset = end;
      if (bytes.length != size) continue;
      final value = bytes.takeBytes();
      if (header) {
        size = ByteData.sublistView(value).getUint32(0);
        if (size < 1 || size > limits[index]) throw const FormatException();
      } else {
        yield value;
        size = 4;
        if (++index == limits.length) return;
      }
      header = !header;
    }
  }
}

Future<Uint8List> _read(StreamIterator<Uint8List> frames,
    {Duration wait = _timeout}) async {
  if (!await frames.moveNext().timeout(wait)) throw const FormatException();
  return frames.current;
}

Future<void> _send(Socket s, List<int> bytes) async {
  s.add((ByteData(4)..setUint32(0, bytes.length)).buffer.asUint8List());
  s.add(bytes);
  await s.flush().timeout(_timeout);
}

class LinkSender {
  LinkSender._(this._server, this._data, Duration lifetime)
      : code = LinkCode._(_server.address, _server.port, _random(16)) {
    _timer = Timer(lifetime, close);
    _server.listen(_accept, onError: (_) => close());
  }
  final ServerSocket _server;
  final LinkCode code;
  final List<int> _data;
  late final Timer _timer;
  final _clients = <Socket>{};
  final _done = Completer<bool>();
  final _peer = Completer<String?>();
  final _approval = Completer<bool>();
  Future<String?> get peer => _peer.future;
  void approve() {
    if (_claimed && !_approval.isCompleted) _approval.complete(true);
  }

  Future<bool> get done => _done.future;
  bool _claimed = false;
  static Future<List<InternetAddress>> addresses() async => [
        for (final iface
            in await NetworkInterface.list(type: InternetAddressType.IPv4))
          if (!RegExp('^(tun|docker|veth|br-|virbr|utun)', caseSensitive: false)
              .hasMatch(iface.name))
            for (final ip in iface.addresses)
              if (_local(ip)) ip,
      ];
  static Future<LinkSender> start(
      InternetAddress address, Map<String, dynamic> records,
      {Duration lifetime = const Duration(minutes: 2)}) async {
    if (!_local(address) ||
        records['servers'] is! List ||
        records['subscriptions'] is! List) {
      throw const FormatException();
    }
    final data = utf8.encode(jsonEncode({
      'servers': records['servers'],
      'subscriptions': records['subscriptions']
    }));
    if (data.length > _limit) throw const FormatException();
    return LinkSender._(await ServerSocket.bind(address, 0), data, lifetime);
  }

  Future<void> _accept(Socket socket) async {
    if (_claimed ||
        _done.isCompleted ||
        _clients.length >= 4 ||
        !_local(socket.remoteAddress)) {
      socket.destroy();
      return;
    }
    _clients.add(socket);
    var claimedHere = false;
    try {
      final challenge = _random(16);
      await _send(socket, challenge);
      final frames = StreamIterator(_frames(socket, [28, 28]));
      final proof = await _read(frames);
      await code._open('request', challenge, proof);
      if (_claimed || _done.isCompleted) return;
      _claimed = claimedHere = true;
      _peer.complete(socket.remoteAddress.address);
      await _server.close();
      // A receiver can leave the approval screen at any time. Observe the
      // stream while waiting so a canceled transfer cannot look successful.
      final delivery = _read(frames, wait: const Duration(seconds: 60))
          .then((ack) => code._open('received', challenge, ack))
          .then((_) => true, onError: (_) => false);
      final approved = await Future.any([
        _approval.future,
        delivery.then((_) => false),
      ]).timeout(const Duration(seconds: 40));
      if (!approved || _done.isCompleted) {
        return;
      }
      await _send(socket, await code._seal('records', challenge, _data));
      if (!await delivery.timeout(_timeout)) return;
      if (!_done.isCompleted) _done.complete(true);
    } catch (_) {
      /* Discard malformed, unauthenticated and timed-out requests. */
    } finally {
      socket.destroy();
      _clients.remove(socket);
      if (claimedHere) close();
    }
  }

  void close() {
    _timer.cancel();
    if (!_peer.isCompleted) _peer.complete(null);
    if (!_approval.isCompleted) _approval.complete(false);
    if (!_done.isCompleted) _done.complete(false);
    _server.close();
    for (final s in _clients) {
      s.destroy();
    }
  }
}
