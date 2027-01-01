import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

enum SourceApp {
  v2ray('v2rayN / v2rayNG'),
  hiddify('Hiddify'),
  happ('Happ'),
  v2box('V2Box'),
  karing('Karing'),
  other('Other');

  const SourceApp(this.label);
  final String label;
}

/// No network activity or writes during discovery. Never interpret arbitrary
/// HTTP values from a JSON settings document as subscriptions.
class Migration {
  final links = <String>{};
  final subscriptions = <String>{};
  int skipped = 0;
  bool get empty => links.isEmpty && subscriptions.isEmpty;
  static const _limit = 4 * 1024 * 1024;
  int _size = 0;

  // Many Linux distributions only ship the unversioned symlink with the
  // development headers. Configure the runtime library in the reading isolate.
  static Sqlite3 get database {
    open.overrideFor(
        OperatingSystem.linux, () => DynamicLibrary.open('libsqlite3.so.0'));
    return sqlite3;
  }

  static Future<Migration> discover(SourceApp source, {Set<String>? roots}) =>
      Isolate.run(() {
        final m = Migration();
        if (Platform.isAndroid || source == SourceApp.other) return m;
        final env = Platform.environment,
            home = Platform.environment['HOME'] ?? env['USERPROFILE'];
        final bases = roots ??
            <String?>{
              env['APPDATA'],
              env['LOCALAPPDATA'],
              env['XDG_CONFIG_HOME'],
              env['XDG_DATA_HOME'],
              if (home != null) ...[
                p.join(home, '.config'),
                p.join(home, '.local', 'share'),
                p.join(home, 'Library', 'Application Support'),
                p.join(home, 'Desktop'),
                home
              ]
            };
        final folders = switch (source) {
          SourceApp.v2ray => ['v2rayN', 'v2rayn', '.v2rayN'],
          SourceApp.hiddify => [
              'app.hiddify.com',
              'hiddify',
              'HiddifyNext',
              'Hiddify',
              p.join('Hiddify', 'hiddify')
            ],
          SourceApp.karing => [
              'karing',
              'Karing',
              'com.nebula.karing',
              p.join('Karing', 'karing')
            ],
          _ => [source.label, source.label.toLowerCase()],
        };
        for (final base in bases.whereType<String>().where(p.isAbsolute)) {
          for (final folder in folders) {
            final dir = p.join(base, folder);
            if (!Directory(dir).existsSync()) continue;
            for (final name in [
              if (source == SourceApp.v2ray) ...[
                p.join('guiConfigs', 'guiNDB.db'),
                p.join('guiConfigs', 'guiNConfig.json'),
                'guiNDB.db'
              ],
              if (source == SourceApp.hiddify) 'db.sqlite',
              if (source == SourceApp.karing) ...[
                'subscribe.json',
                p.join('config', 'subscribe.json')
              ],
              'profiles.json',
              'subscriptions.json',
              'servers.txt',
            ]) {
              final file = File(p.join(dir, name));
              if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
                  FileSystemEntityType.file) {
                continue;
              }
              try {
                m._file(file);
              } catch (_) {
                m.skipped++;
              }
            }
          }
        }
        return m;
      });

  static Future<Migration> readFile(String path) =>
      Isolate.run(() => Migration().._file(File(path)));

  void _file(File file) {
    final ext = p.extension(file.path).toLowerCase();
    if (!Platform.isAndroid && ['.db', '.sqlite', '.sqlite3'].contains(ext)) {
      if (file.lengthSync() > 64 * 1024 * 1024) throw const FormatException();
      final db = database.open(file.path, mode: OpenMode.readOnly);
      try {
        db.execute('PRAGMA trusted_schema=OFF');
        final tables = db
            .select(
                "SELECT lower(name) AS name FROM sqlite_master WHERE type='table'")
            .map((e) => e['name'])
            .toSet();
        if (tables.contains('profile_entries')) {
          for (final row in db
              .select('SELECT url AS url FROM profile_entries LIMIT 128')) {
            if (row['url'] is String) _line(row['url']);
          }
        }
        if (tables.contains('subitem')) {
          for (final row
              in db.select('SELECT url AS url FROM SubItem LIMIT 128')) {
            if (row['url'] is String) _line(row['url']);
          }
        }
        if (tables.contains('profileitem')) {
          for (final row in db.select('SELECT * FROM ProfileItem LIMIT 5000')) {
            _profile(row);
          }
        }
      } finally {
        db.dispose();
      }
      return;
    }
    if (file.lengthSync() > _limit) throw const FormatException();
    parse(file.readAsStringSync());
  }

  void parse(String input) {
    if (input.length > _limit) throw const FormatException();
    var text = input.trim();
    if (text.isEmpty) return;
    if (!text.contains('://') &&
        !text.startsWith('{') &&
        !text.startsWith('[')) {
      try {
        text = utf8
            .decode(base64
                .decode(base64.normalize(text.replaceAll(RegExp(r'\s'), ''))))
            .trim();
      } on FormatException {
        skipped++;
        return;
      }
    }
    if (text.startsWith('{') || text.startsWith('[')) {
      _json(jsonDecode(text), false, 0);
    } else {
      for (final line in const LineSplitter().convert(text)) {
        _line(line);
      }
    }
  }

  void _json(dynamic value, bool inProfiles, int depth) {
    if (depth > 8) return;
    if (value is String) {
      _line(value);
      return;
    }
    if (value is List) {
      for (final item in value) {
        _json(item, true, depth + 1);
      }
      return;
    }
    if (value is! Map) return;
    final row = {
      for (final e in value.entries) e.key.toString().toLowerCase(): e.value
    };
    if (row.containsKey('configtype')) {
      _profile(row);
      return;
    }
    if (row['server'] is String &&
        row['server_port'] != null &&
        row['type'] != null) {
      _singBox(row);
      return;
    }
    for (final e in row.entries) {
      if ([
            'profiles',
            'subscriptions',
            'subitem',
            'servers',
            'items',
            'outbounds',
            'vmess',
            'links'
          ].contains(e.key) &&
          e.value is List) {
        _json(e.value, true, depth + 1);
      } else if (e.value is String &&
          (['subscriptionurl', 'suburl', 'sharelink', 'link'].contains(e.key) ||
              inProfiles && e.key == 'url')) {
        _line(e.value);
      }
    }
  }

  void _line(String value) {
    final s = value.trim();
    if (s.isEmpty || s.startsWith('#')) return;
    if (s.contains(RegExp(r'[\r\n]')) ||
        s.length > 16384 ||
        _size + s.length + 1 > _limit) {
      skipped++;
      return;
    }
    final scheme = s.split('://').first.toLowerCase();
    if (['http', 'https'].contains(scheme)) {
      final u = Uri.tryParse(s);
      if (u == null ||
          u.host.isEmpty ||
          u.userInfo.isNotEmpty ||
          s.contains(RegExp(r'\s')) ||
          subscriptions.length >= 128) {
        skipped++;
        return;
      }
      if (subscriptions.add(s)) _size += s.length + 1;
    } else if (['vless', 'vmess', 'trojan', 'ss', 'shadowsocks']
            .contains(scheme) &&
        s.contains('://') &&
        links.length < 5000) {
      if (links.add(s)) _size += s.length + 1;
    } else {
      skipped++;
    }
  }

  void _singBox(Map<String, dynamic> row) {
    try {
      if (row['plugin'] != null || row['detour'] != null) {
        throw const FormatException();
      }
      final tls = row['tls'] as Map? ?? {},
          reality = tls['reality'] as Map? ?? {},
          transport = row['transport'] as Map? ?? {};
      _profile({
        'configtype': row['type'],
        'remarks': row['tag'],
        'address': row['server'],
        'port': row['server_port'],
        'password': row['uuid'] ?? row['password'],
        'security': row['method'],
        'network': transport['type'],
        'streamsecurity': reality['enabled'] == true
            ? 'reality'
            : tls['enabled'] == true
                ? 'tls'
                : 'none',
        'sni': tls['server_name'],
        'publickey': reality['public_key'],
        'shortid': reality['short_id'],
        'flow': row['flow'],
        'fingerprint': tls['utls']?['fingerprint'],
        'alpn': (tls['alpn'] as List?)?.join(','),
        'requesthost':
            transport['headers']?['Host'] ?? transport['headers']?['host'],
        'path': transport['path'],
        'servicename': transport['service_name']
      });
    } catch (_) {
      skipped++;
    }
  }

  // Convert supported v2rayN rows to the same share links as manual imports.
  // Subscription-owned nodes will be fetched from their source on import.
  void _profile(Map row) {
    try {
      final fields = {
        for (final e in row.entries) e.key.toString().toLowerCase(): e.value
      };
      String field(String k) => fields[k]?.toString().trim() ?? '';
      if (['true', '1'].contains(field('issub').toLowerCase()) &&
          subscriptions.isNotEmpty) {
        return;
      }
      for (final k in ['protocolextra', 'protoextraobj', 'transportextra']) {
        final extra = fields[k];
        if (extra == null || extra == '') continue;
        final values = extra is String ? jsonDecode(extra) : extra;
        if (values is Map) {
          for (final e in values.entries) {
            if (e.value != null && e.value != '') {
              fields[e.key.toString().toLowerCase()] = e.value;
            }
          }
        }
      }
      final kind = switch (field('configtype').toLowerCase()) {
        '1' || 'vmess' => 'vmess',
        '3' || 'shadowsocks' => 'ss',
        '5' || 'vless' => 'vless',
        '6' || 'trojan' => 'trojan',
        _ => ''
      };
      final password =
          field('password').isEmpty ? field('id') : field('password');
      final host = field('address'),
          port = int.tryParse(field('port')),
          name = field('remarks');
      final net =
          switch (field('network')) { '' || 'raw' => 'tcp', final n => n };
      final security = field('streamsecurity');
      if (kind.isEmpty ||
          host.isEmpty ||
          password.isEmpty ||
          port == null ||
          port < 1 ||
          port > 65535 ||
          !['tcp', 'ws', 'grpc', 'h2', 'http'].contains(net) ||
          !['', 'tls', 'none', 'reality'].contains(security) ||
          (security == 'reality' &&
              (kind != 'vless' || field('publickey').isEmpty))) {
        throw const FormatException();
      }
      if (kind == 'vmess') {
        final data = {
          'v': '2',
          'ps': name,
          'add': host,
          'port': port,
          'id': password,
          'net': net,
          'tls': security,
          'path': field('path'),
          'serviceName': field('servicename'),
          'alpn': field('alpn'),
          'sni': field('sni'),
          'host': field('requesthost'),
          'fp': field('fingerprint')
        };
        _line('vmess://${base64.encode(utf8.encode(jsonEncode(data)))}');
        return;
      }
      var auth = Uri.encodeComponent(password);
      if (kind == 'ss') {
        final method =
            field('ssmethod').isEmpty ? field('security') : field('ssmethod');
        if (method.isEmpty || net != 'tcp' || security == 'tls') {
          throw const FormatException();
        }
        auth = base64Url
            .encode(utf8.encode('$method:$password'))
            .replaceAll('=', '');
      }
      final params = {
        'type': net,
        'security': security,
        'sni': field('sni'),
        'fp': field('fingerprint'),
        'flow': field('flow'),
        'pbk': field('publickey'),
        'sid': field('shortid'),
        'path': field('path'),
        'host': field('requesthost'),
        'alpn': field('alpn'),
        'serviceName': field('servicename').isEmpty && net == 'grpc'
            ? field('path')
            : field('servicename')
      }..removeWhere((_, v) => v.isEmpty);
      _line(Uri(
              scheme: kind,
              userInfo: auth,
              host: host,
              port: port,
              queryParameters: kind == 'ss' ? null : params,
              fragment: name)
          .toString());
    } catch (_) {
      skipped++;
    }
  }
}
