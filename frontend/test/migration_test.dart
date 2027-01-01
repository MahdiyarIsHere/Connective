import 'dart:convert';
import 'dart:io';

import 'package:connective/services/android_bridge.dart';
import 'package:connective/services/first_run.dart';
import 'package:connective/services/migration.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Install extends AndroidBridge {
  _Install(this.fresh);
  final bool fresh;
  @override
  Future<Map<Object?, Object?>> installInfo() async => {'fresh': fresh};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const link = 'trojan://abc@server.example:443#Test';
  const sub = 'https://example.org/sub?id=7';

  test(
      'offer setup once on a fresh install and skip existing users and updates',
      () async {
    SharedPreferences.setMockInitialValues({});
    expect(await FirstRun.check(bridge: _Install(false)), isFalse);
    expect(await FirstRun.check(bridge: _Install(true)), isTrue);
    expect(await FirstRun.check(bridge: _Install(true)), isFalse);
    SharedPreferences.setMockInitialValues({'theme': 'dark'});
    expect(await FirstRun.check(bridge: _Install(true)), isFalse);
    final dir = await Directory.systemTemp.createTemp('first-run');
    addTearDown(() => dir.delete(recursive: true));
    expect(FirstRun.hasData(dir), isFalse);
    await File('${dir.path}/servers.json').writeAsString('[]');
    expect(FirstRun.hasData(dir), isTrue);
  });

  test('share lists, base64, export containers and unsupported entries', () {
    final data = Migration()
      ..parse('# comment\n$link\r\n$link\n$sub\nunsupported://foo')
      ..parse(base64Url.encode(utf8.encode('$link\n$sub')).replaceAll('=', ''))
      ..parse(jsonEncode({
        'url': 'https://example.org/docs',
        'profiles': [
          {'url': sub}
        ],
        'servers': [
          {'shareLink': link}
        ],
        'testUrl': 'https://example.org/ping'
      }));
    expect(data.links, {link});
    expect(data.subscriptions, {sub});
    expect(data.skipped, 1);
    final unsupported = Migration()
      ..parse('not an export!')
      ..parse('file:///tmp/test\nhttps://name:pw@example.org/\nhttp://');
    expect(unsupported.empty, isTrue);
    expect(unsupported.skipped, 4);
    expect(
        () => data.parse('a' * (4 * 1024 * 1024 + 1)), throwsFormatException);
  });

  test('sing-box transports and authentication survive conversion', () {
    final data = Migration()
      ..parse(jsonEncode({
        'outbounds': [
          {
            'type': 'vless',
            'tag': 'My VPN',
            'server': '2001:db8::1',
            'server_port': 443,
            'uuid': '11111111-1111-4111-8111-111111111111',
            'tls': {
              'enabled': true,
              'server_name': 'sni.example',
              'utls': {'fingerprint': 'chrome'},
              'reality': {
                'enabled': true,
                'public_key': 'public',
                'short_id': 'ab'
              }
            },
            'transport': {'type': 'grpc', 'service_name': 'test service'}
          },
          {
            'type': 'trojan',
            'server': 'two.example',
            'server_port': 443,
            'password': 'p@ss: /%&',
            'tls': {'enabled': true},
            'transport': {
              'type': 'ws',
              'path': '/a?b=c',
              'headers': {'Host': 'front.example'}
            }
          },
          {
            'type': 'shadowsocks',
            'server': 'three.example',
            'server_port': 8388,
            'method': 'aes-128-gcm',
            'password': 'abc'
          },
          {
            'type': 'vmess',
            'server': 'four.example',
            'server_port': 443,
            'uuid': '11111111-1111-4111-8111-111111111111',
            'transport': {'type': 'grpc', 'service_name': 'test'}
          },
          {'type': 'direct'},
          {
            'type': 'trojan',
            'server': 'ignored.example',
            'server_port': 80,
            'password': 'abc',
            'detour': 'other'
          }
        ]
      }));
    expect(data.links, hasLength(4));
    expect(data.skipped, 1);
    final vless = Uri.parse(data.links.first);
    expect(vless.host, '2001:db8::1');
    expect(vless.queryParameters, containsPair('serviceName', 'test service'));
    expect(vless.queryParameters, containsPair('pbk', 'public'));
    expect(vless.queryParameters, containsPair('security', 'reality'));
    final trojan = Uri.parse(data.links.elementAt(1));
    expect(Uri.decodeComponent(trojan.userInfo), 'p@ss: /%&');
    expect(trojan.queryParameters, containsPair('path', '/a?b=c'));
    expect(trojan.queryParameters, containsPair('host', 'front.example'));
    final ss = Uri.parse(data.links.elementAt(2));
    expect(utf8.decode(base64Url.decode(ss.userInfo)), 'aes-128-gcm:abc');
    expect(
        jsonDecode(utf8.decode(base64.decode(data.links.last.substring(8))))[
            'serviceName'],
        'test');
  });

  test(
      'discovery reads only the chosen app, including read-only SQLite profiles',
      () async {
    final dir = await Directory.systemTemp.createTemp('connective-export');
    addTearDown(() => dir.delete(recursive: true));
    final v2 = await Directory('${dir.path}/v2rayN/guiConfigs')
        .create(recursive: true);
    final v2file = File('${v2.path}/guiNDB.db');
    final db = Migration.database.open(v2file.path);
    db.execute(
        'CREATE TABLE SubItem (Url TEXT); INSERT INTO SubItem VALUES (\'$sub\');');
    db.execute(
        'CREATE TABLE ProfileItem (ConfigType INTEGER, Address TEXT, Port INTEGER, Id TEXT, Remarks TEXT, IsSub INTEGER, ProtocolExtra TEXT);');
    db.execute(
        'INSERT INTO ProfileItem VALUES (6,\'one.example\',443,\'abc\',\'Manual\',0,NULL),(6,\'via-sub.example\',443,\'abc\',\'From sub\',1,NULL),(3,\'ss.example\',8080,NULL,\'Second\',0,?)',
        [
          jsonEncode({'Password': 'abc', 'SSMethod': 'aes-128-gcm'})
        ]);
    db.dispose();
    final original = await v2file.readAsBytes();
    final hiddify = await Directory('${dir.path}/Hiddify').create();
    final profiles = Migration.database.open('${hiddify.path}/db.sqlite');
    profiles.execute(
        "CREATE TABLE profile_entries (url TEXT); INSERT INTO profile_entries VALUES ('https://another.example/feed'), (NULL);");
    profiles.dispose();
    final karing = await Directory('${dir.path}/Karing').create();
    await File('${karing.path}/subscribe.json').writeAsString(jsonEncode([
      {'url': sub}
    ]));
    Future<Migration> find(SourceApp app) =>
        Migration.discover(app, roots: {dir.path});
    final v2data = await find(SourceApp.v2ray);
    expect(v2data.subscriptions, {sub});
    expect(v2data.links, hasLength(2));
    expect(v2data.links.first, startsWith('trojan://abc@one.example:443'));
    expect(v2data.links.last, startsWith('ss://'));
    expect(await v2file.readAsBytes(), original);
    expect((await find(SourceApp.hiddify)).subscriptions,
        {'https://another.example/feed'});
    expect((await find(SourceApp.karing)).subscriptions, {sub});
    expect((await find(SourceApp.happ)).empty, isTrue);
    expect((await find(SourceApp.other)).empty, isTrue);
  });
}
