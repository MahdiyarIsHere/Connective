import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';
import 'package:file_picker/file_picker.dart';
import '../state/app_store.dart';

typedef Document = Map<String, dynamic>;

class Backup {
  static final _header = utf8.encode('ConnectiveBackup1');
  static Future<SecretKey> _derive(String pass, List<int> salt) =>
      Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 600000, bits: 256)
          .deriveKeyFromPassword(password: pass, nonce: salt);
  static Future<Uint8List> seal(Document data, String pass) =>
      Isolate.run(() async {
        final random = Random.secure();
        final salt = List.generate(16, (_) => random.nextInt(256));
        final box = await AesGcm.with256bits().encrypt(
            utf8.encode(jsonEncode(data)),
            secretKey: await _derive(pass, salt),
            aad: _header);
        return Uint8List.fromList(
            [..._header, ...salt, ...box.concatenation()]);
      });
  static Future<Document> open(Uint8List bytes, String pass) =>
      Isolate.run(() async {
        if (bytes.length > 32 * 1024 * 1024 ||
            bytes.length < _header.length + 44 ||
            !bytes.buffer
                .asUint8List(bytes.offsetInBytes, _header.length)
                .indexed
                .every((p) => _header[p.$1] == p.$2)) {
          throw const FormatException();
        }
        final salt = bytes.sublist(_header.length, _header.length + 16);
        final box = SecretBox.fromConcatenation(
            bytes.sublist(_header.length + 16),
            nonceLength: 12,
            macLength: 16);
        final plain = await AesGcm.with256bits()
            .decrypt(box, secretKey: await _derive(pass, salt), aad: _header);
        final doc = jsonDecode(utf8.decode(plain)) as Document;
        if (doc['servers'] is! List ||
            doc['subscriptions'] is! List ||
            doc['settings'] is! Document) {
          throw const FormatException();
        }
        return doc;
      });
  static Future<Document> snapshot(AppStore store) async {
    final raw = await store.client.call('backup.snapshot') as Map;
    return {
      'platform': Platform.operatingSystem,
      'servers': raw['servers'] ?? [],
      'subscriptions': raw['subscriptions'] ?? [],
      'selectedServer': raw['selectedServer'] ?? '',
      'settings': {
        for (final e in (raw['settings'] as Map).entries)
          if (const [
            'routingMode',
            'tunEnabled',
            'dnsMode',
            'localDns',
            'remoteDns',
            'ipStrategy',
            'dnsCacheSec',
            'lanMode',
            'autoMtu',
            'blockQuic',
            'stack',
            'killSwitch',
            'mtu',
            'domainRules',
            'splitMode',
            'splitApps',
            'theme'
          ].contains(e.key))
            e.key: e.value
      },
      'accent': store.insights.value('accent'),
      'sort': store.serverSort
    };
  }

  static Future<bool> export(AppStore store, String pass) async {
    final bytes = await seal(await snapshot(store), pass);
    if (bytes.length > 32 * 1024 * 1024) {
      throw const FormatException('File too large');
    }
    final path = await FilePicker.platform
        .saveFile(fileName: 'Connective.connective', bytes: bytes);
    if (path == null) return false;
    if (!Platform.isAndroid) await File(path).writeAsBytes(bytes, flush: true);
    return true;
  }

  static Future<void> restore(AppStore store, Document data,
      {required bool replace, bool recordsOnly = false}) async {
    final sort = data['sort'] as String? ?? 'original';
    final accent = data['accent'] as String? ?? '';
    await store.client.call('backup.restore', {
      ...data,
      'replace': replace,
      'recordsOnly': recordsOnly,
      'linkImport': false
    });
    if (!recordsOnly) {
      store.insights.set('accent', accent);
      store.setServerSort(sort);
    }
    await store.refreshAll();
  }

  static Future<void> mergeLink(AppStore store, Document data) async {
    await store.client.call('backup.restore', {
      'linkImport': true,
      'servers': data['servers'],
      'subscriptions': data['subscriptions'],
    });
    await store.refreshAll();
  }
}
