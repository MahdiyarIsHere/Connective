import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';

/// Shared live-backend harness: loopback sing-box servers + real
/// connectived, proxy-only (no privileges, no system changes).
/// Nothing is mocked; ports are unique per run.
///
/// Tests that connect must guard with
/// `if (skipIfHostTunPolluted(lab)) return;` first: a dev host
/// running the real app (connective0 up) makes proxy-only connects
/// fail routing verification by design. Returns true when skipped
/// (markTestSkipped alone does not abort execution in plain test()).
bool skipIfHostTunPolluted(Lab lab) {
  if (!lab.hostTunPolluted) return false;
  markTestSkipped(
      'host has a live connective0 TUN (real Connective running?) — '
      'proxy-only lab connect cannot pass routing verification here');
  return true;
}

class Lab {
  late Directory dir;
  late String sock;
  Process? daemon;

  /// PID of the test daemon for precise signaling (never pattern-match).
  int? get daemonPid => daemon?.pid;
  final List<Process> procs = [];

  late int ss1Port;
  late int ss2Port;
  late int subPort;
  late int mixedPort;
  late int clashPort;

  static Future<int> _freePort() async {
    final s = await ServerSocket.bind('127.0.0.1', 0);
    final p = s.port;
    await s.close();
    return p;
  }

  static String get home {
    // GitHub Windows runners (and Windows generally) have no $HOME;
    // PowerShell ~ and our CI layout use USERPROFILE instead.
    return Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        Directory.systemTemp.path;
  }

  /// True when the HOST already has our TUN adapter up (a real
  /// Connective install running on this dev machine). Connect tests
  /// run proxy-only, and the daemon's routing verification then
  /// (correctly) refuses: "egress unexpectedly via TUN connective0".
  /// Such a host cannot run connect tests — skip with a reason
  /// instead of failing cryptically. CI runners never have it.
  bool get hostTunPolluted {
    try {
      if (Platform.isWindows) {
        final r = Process.runSync('netsh', ['interface', 'show', 'interface']);
        return (r.stdout as String).toLowerCase().contains('connective0');
      }
      // Directory, not File: /sys/class/net/<if> is a symlink to a
      // directory, and File.existsSync() returns false for it.
      return Directory('/sys/class/net/connective0').existsSync();
    } catch (_) {
      return false;
    }
  }

  String get labBin => '$home/.local/share/connective/lab-bin';

  String get daemonBin =>
      Platform.isWindows ? '$labBin/connectived.exe' : '$labBin/connectived';

  // Flat next to the daemon: the daemon's TrustedBinary gate
  // (bug13) only trusts binaries shipped next to connectived (or
  // root-owned), so a versioned subdir corePath makes every
  // settings.update in the lab reject — TUN stays on and every
  // proxy-only connect fails. Mirror the shipped layout exactly.
  String get singBox {
    final bin = Platform.isWindows ? 'sing-box.exe' : 'sing-box';
    return '$labBin/$bin';
  }

  // Pinned sing-box artifacts (keep in sync with .github/versions.env).
  static const _sbVersion = '1.14.9';
  static const _sbLinuxSha =
      '24cadd90f6907ea0c5786a7dd61a3bfc1aa6b6fd0c4455fcf8737b57f6018f33';
  static const _sbWindowsSha =
      '51fe912f6b357aca1863a747e9e521603c922fdc1557eecbef5f1271186c76f1';

  /// Self-contain the harness: build connectived from ../backend and
  /// download+hash-verify sing-box when the lab-bin staging is
  /// missing, instead of failing every lab test on a clean checkout
  /// (CI staging steps remain as a fast path — present files win).
  Future<void> ensureBinaries() async {
    final hasDaemon = File(daemonBin).existsSync();
    final hasSingBox = File(singBox).existsSync();
    if (hasDaemon && hasSingBox) return;
    await Directory(labBin).create(recursive: true);
    if (!hasDaemon) {
      final backend = Directory('${Directory.current.path}/../backend');
      if (!backend.existsSync()) {
        throw StateError(
            'lab: connectived missing and no backend checkout at ${backend.path} — '
            'stage lab binaries (see .github/workflows/ci.yml) or run from the repo');
      }
      final r = await Process.run('go',
          ['build', '-tags', 'with_utls', '-o', daemonBin, './cmd/connectived'],
          workingDirectory: backend.path);
      if (r.exitCode != 0) {
        throw StateError('lab: go build connectived failed: ${r.stderr}');
      }
    }
    if (!hasSingBox) {
      final isWin = Platform.isWindows;
      final dirName =
          'sing-box-$_sbVersion-${isWin ? 'windows' : 'linux'}-amd64';
      final archive = isWin ? '$dirName.zip' : '$dirName.tar.gz';
      final url =
          'https://github.com/SagerNet/sing-box/releases/download/v$_sbVersion/$archive';
      final archiveFile = File('$labBin/$archive');
      final client = HttpClient();
      try {
        final req = await client.getUrl(Uri.parse(url));
        final resp = await req.close();
        if (resp.statusCode != 200) {
          throw StateError('lab: sing-box download HTTP ${resp.statusCode}');
        }
        final bytes = await resp
            .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk));
        final digest = crypto.sha256.convert(bytes).toString();
        final want = isWin ? _sbWindowsSha : _sbLinuxSha;
        if (digest != want) {
          throw StateError('lab: sing-box sha256 mismatch: $digest != $want');
        }
        await archiveFile.writeAsBytes(bytes, flush: true);
      } finally {
        client.close();
      }
      final dest = Directory(labBin);
      await dest.create(recursive: true);
      final r = isWin
          ? await Process.run('tar', [
              '-xf',
              archiveFile.path,
              '-C',
              dest.path,
              '--strip-components=1'
            ])
          : await Process.run('tar', [
              '-xzf',
              archiveFile.path,
              '-C',
              dest.path,
              '--strip-components=1'
            ]);
      if (r.exitCode != 0) {
        throw StateError('lab: sing-box extract failed: ${r.stderr}');
      }
    }
  }

  /// DNS config for the loopback test servers.
  ///
  /// `type: local` resolves through the OS interface DNS, which is empty in
  /// sandboxed/containerized CI (sing-box reports "link has no DNS servers
  /// configured"). Prefer an explicit upstream from resolv.conf when the OS
  /// exposes one; fall back to `local` on machines where it works.
  static List<Map<String, String>> _labDnsServers() {
    for (final path in const [
      '/run/systemd/resolve/resolv.conf',
      '/etc/resolv.conf',
    ]) {
      try {
        final file = File(path);
        if (!file.existsSync()) continue;
        for (final line in file.readAsLinesSync()) {
          final match = RegExp(r'^nameserver\s+(\S+)').firstMatch(line.trim());
          final address = match?.group(1);
          if (address == null || address.startsWith('127.')) continue;
          if (!address.contains('.')) continue; // skip IPv6 for the harness
          return [
            {'tag': 'local-dns', 'type': 'udp', 'server': address},
          ];
        }
      } catch (_) {
        // Unreadable resolv.conf: try the next path, then fall back.
      }
    }
    return [
      {'tag': 'local-dns', 'type': 'local'},
    ];
  }

  /// Extra environment for the daemon (merged over the test process
  /// environment). Update tests use it to point CONNECTIVE_UPDATE_PROVIDER
  /// at fixture dirs and enable CONNECTIVE_UPDATE_TEST_APPLY.
  Future<void> start({Map<String, String>? extraEnv}) async {
    await ensureBinaries();
    ss1Port = await _freePort();
    ss2Port = await _freePort();
    subPort = await _freePort();
    mixedPort = await _freePort();
    clashPort = await _freePort();
    dir = await Directory.systemTemp.createTemp('conntest');
    final sub = File('${dir.path}/sub.txt');
    const b64 = 'YWVzLTEyOC1nY206Y29ubmVjdGl2ZS1lMmUtdGVzdA==';
    await sub.writeAsString(
        'ss://$b64@127.0.0.1:$ss1Port#T1\nss://$b64@127.0.0.1:$ss2Port#T2\n');
    final srv = await HttpServer.bind('127.0.0.1', subPort);
    srv.listen((req) async {
      if (req.uri.path != '/sub') {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      final mode = req.uri.queryParameters['mode'] ?? 'ok';
      if (mode == 'garbage') {
        req.response.write('this is not a subscription {{{{{');
        await req.response.close();
        return;
      }
      if (mode == 'empty') {
        req.response.write('\n\n');
        await req.response.close();
        return;
      }
      final count = int.tryParse(req.uri.queryParameters['n'] ?? '0') ?? 0;
      if (count > 0) {
        // Deterministic synthetic nodes for large-list tests.
        final buf = StringBuffer();
        for (var i = 0; i < count.clamp(1, 2000); i++) {
          final uuid =
              '11111111-2222-4333-8444-${i.toRadixString(16).padLeft(12, '0')}';
          buf.writeln(
              'vless://$uuid@10.99.0.${(i % 250) + 1}:${1000 + (i % 60000)}?encryption=none#Perf-$i');
        }
        req.response.write(buf.toString());
        await req.response.close();
        return;
      }
      req.response.headers.set('subscription-userinfo',
          'upload=1; download=2; total=100; expire=1780000000');
      await req.response.addStream(sub.openRead());
      await req.response.close();
    });

    Future<Process> ss(int port) async {
      final cfg = File('${dir.path}/ss$port.json');
      await cfg.writeAsString(json.encode({
        'log': {'level': 'warning'},
        'dns': {'servers': _labDnsServers(), 'final': 'local-dns'},
        'inbounds': [
          {
            'type': 'shadowsocks',
            'tag': 'ss-in',
            'listen': '127.0.0.1',
            'listen_port': port,
            'method': 'aes-128-gcm',
            'password': 'connective-e2e-test'
          }
        ],
        'outbounds': [
          {'type': 'direct', 'tag': 'direct'}
        ],
        // Only these loopback proxies know how to reach the .test fixture.
        // A direct request (or accidental use of the OS resolver) must fail.
        'route': {
          'rules': [
            {
              'domain': ['service.connective.test'],
              'action': 'route',
              'outbound': 'direct',
              'override_address': '127.0.0.1',
              'override_port': subPort,
            }
          ],
          'final': 'direct'
        }
      }));
      final p = await Process.start(singBox, ['run', '-c', cfg.path]);
      procs.add(p);
      return p;
    }

    await ss(ss1Port);
    await ss(ss2Port);
    await Future.delayed(const Duration(seconds: 1));

    // Windows daemons ignore $HOME (LOCALAPPDATA rules), so point the
    // data dir explicitly for isolation on every OS.
    dataDir = Platform.isWindows
        ? '${dir.path}/data'
        : '${dir.path}/.local/share/connective';
    daemon = await Process.start(daemonBin, [], environment: {
      'HOME': dir.path,
      'CONNECTIVE_DATA_DIR': dataDir,
      ...?extraEnv
    });
    // Daemon stderr -> file for post-mortem (flutter swallows child
    // stdio). Kept on failure via CONNECTIVE_KEEP_LAB=1.
    _daemonLog = File('${dir.path}/daemon-stderr.log').openWrite();
    daemon!.stderr.listen(_daemonLog!.add);
    sock = '$dataDir/connectived.sock';
    for (var i = 0; i < 50 && !await File(sock).exists(); i++) {
      await Future.delayed(const Duration(milliseconds: 200));
    }
    assert(await File(sock).exists(), 'daemon socket missing');

    // Listener to keep the HttpServer alive.
    _subServer = srv;
  }

  /// Data dir the daemon was pointed at (for tests that restart it).
  late String dataDir;

  HttpServer? _subServer;
  IOSink? _daemonLog;

  void _killQuietly(Process? p, {required bool force}) {
    if (p == null) return;
    try {
      // Windows: SIGTERM is unsupported (throws SignalException,
      // surfacing after test completion) — TerminateProcess only.
      if (Platform.isWindows || force) {
        p.kill(ProcessSignal.sigkill);
      } else {
        p.kill(ProcessSignal.sigterm);
      }
    } catch (_) {}
  }

  Future<void> stop() async {
    _killQuietly(daemon, force: false);
    for (final p in procs) {
      _killQuietly(p, force: false);
    }
    await Future.delayed(const Duration(seconds: 1));
    _killQuietly(daemon, force: true);
    for (final p in procs) {
      _killQuietly(p, force: true);
    }
    await _subServer?.close(force: true);
    await _daemonLog?.flush();
    await _daemonLog?.close();
    if (Platform.environment['CONNECTIVE_KEEP_LAB'] == '1') {
      // ignore: avoid_print
      print('LAB kept at ${dir.path}');
      return;
    }
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  }
}
