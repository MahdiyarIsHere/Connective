import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import '../state/app_store.dart';
import 'backup.dart';

/// Scheduled copies use the same portable envelope and restore flow as exports.
/// The schedule runs while the UI is alive and catches up at launch.
class ScheduledBackup {
  ScheduledBackup({Future<String> Function(String, [String?])? credentials})
      : _secret = credentials ?? _systemSecret;
  final Future<String> Function(String, [String?]) _secret;
  bool _busy = false;
  static const _actions = MethodChannel('connective/actions');
  static Future<Directory> _folder() async =>
      Directory('${(await getApplicationSupportDirectory()).path}/backups')
          .create(recursive: true);

  // No passphrase in a process argument, preference, diagnostic or backup name.
  static Future<String> _systemSecret(String op, [String? value]) async {
    if (Platform.isAndroid) {
      return await _actions
              .invokeMethod<String>('backupKey', {'op': op, 'value': value}) ??
          '';
    }
    late Process p;
    if (Platform.isLinux) {
      p = await Process.start('/usr/bin/secret-tool', [
        op,
        if (op == 'store') '--label=Connective scheduled backups',
        'application',
        'connective',
        'purpose',
        'scheduled-backup'
      ]);
    } else if (Platform.isWindows) {
      final file = File('${(await _folder()).path}/pass.dpapi');
      if (op == 'clear') {
        if (await file.exists()) await file.delete();
        return '';
      }
      const init =
          r'''$ErrorActionPreference='Stop'; Add-Type -AssemblyName System.Security; $scope=[Security.Cryptography.DataProtectionScope]::CurrentUser; ''';
      const protect =
          r'''$data=[Convert]::FromBase64String([Console]::ReadLine()); [IO.File]::WriteAllBytes($env:CONNECTIVE_KEY,[Security.Cryptography.ProtectedData]::Protect($data,$null,$scope))''';
      const lookup =
          r'''[Console]::Write([Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($env:CONNECTIVE_KEY),$null,$scope)))''';
      p = await Process.start(
          '${Platform.environment['SystemRoot']}\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            init + (op == 'store' ? protect : lookup)
          ],
          environment: {
            'CONNECTIVE_KEY': file.path
          });
    } else {
      throw UnsupportedError('No secure storage');
    }
    final out = p.stdout.transform(utf8.decoder).join();
    final errors = p.stderr.drain<void>();
    if (value != null) p.stdin.write(base64Encode(utf8.encode(value)));
    await p.stdin.close();
    final code =
        await p.exitCode.timeout(const Duration(seconds: 60), onTimeout: () {
      p.kill();
      return -1;
    });
    await errors;
    final result = (await out).trim();
    if (code != 0) throw StateError('Unlock system credentials storage');
    return op == 'lookup' ? utf8.decode(base64Decode(result)) : '';
  }

  Future<void> configure(AppStore store, int days, [String? password]) async {
    if (_busy) throw StateError('Backup in progress');
    _busy = true;
    try {
      if (days == 0) {
        if (store.insights.value('backupDays').isNotEmpty ||
            store.insights.flag('backupFailed')) {
          await _secret('clear');
          store.insights.set('backupDays', '');
          store.insights.set('backupFailed', false);
        }
        return;
      }
      if (password == null ||
          password.trim().length < 12 ||
          ![1, 7, 30].contains(days)) {
        throw const FormatException();
      }
      await _secret('store', password);
      try {
        if (await _secret('lookup') != password) {
          throw StateError('Cannot verify saved credential');
        }
      } catch (_) {
        // Never continue a previous schedule using an unverified password.
        store.insights.set('backupDays', '');
        store.insights.set('backupFailed', true);
        await _secret('clear');
        rethrow;
      }
      store.insights.set('backupDays', '$days');
    } finally {
      _busy = false;
    }
    await runIfDue(store, force: true);
  }

  Future<void> runIfDue(AppStore store, {bool force = false}) async {
    final prefs = store.insights;
    final days = int.tryParse(prefs.value('backupDays'));
    final last = DateTime.tryParse(prefs.value('lastBackup'));
    if (force && (_busy || !store.backendAlive)) {
      throw StateError('Backup unavailable');
    }
    if (days == null ||
        ![1, 7, 30].contains(days) ||
        _busy ||
        !store.backendAlive ||
        (!force &&
            last != null &&
            DateTime.now().difference(last).inDays < days)) {
      return;
    }
    _busy = true;
    try {
      final key = await _secret('lookup');
      if (key.length < 12) throw StateError('Credential unavailable');
      final bytes = await Backup.seal(await Backup.snapshot(store), key);
      if (bytes.length > 32 * 1024 * 1024) throw const FormatException();
      final path =
          '${(await _folder()).path}/Connective-${DateTime.now().millisecondsSinceEpoch}.connective';
      final tmp = await File('$path.tmp').writeAsBytes(bytes, flush: true);
      await tmp.rename(path);
      for (final old in (await copies()).skip(7)) {
        await old.delete();
      }
      prefs.set('lastBackup', DateTime.now().toIso8601String());
      prefs.set('backupFailed', false);
    } catch (_) {
      prefs.set('backupFailed', true);
    } finally {
      _busy = false;
    }
  }

  Future<List<File>> copies() async {
    final all = await (await _folder()).list(followLinks: false).toList();
    return all
        .whereType<File>()
        .where((f) => RegExp(r'^Connective-\d+\.connective$')
            .hasMatch(f.uri.pathSegments.last))
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path));
  }

  Future<void> exportCopy(File file) async {
    final bytes = await file.readAsBytes();
    final path = await FilePicker.platform
        .saveFile(fileName: file.uri.pathSegments.last, bytes: bytes);
    if (path != null && !Platform.isAndroid) {
      await File(path).writeAsBytes(bytes, flush: true);
    }
  }
}
