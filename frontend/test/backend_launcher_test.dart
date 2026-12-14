import 'package:connective/services/backend_launcher.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('daemon socket limit counts UTF-8 bytes including profile names', () {
    expect(BackendLauncher.socketPathTooLong('é' * 50), isFalse);
    expect(BackendLauncher.socketPathTooLong('${'é' * 50}x'), isTrue);
  });

  test('quit prevents a pending launcher retry from restarting the daemon',
      () async {
    final launcher = BackendLauncher()..beginShutdown();
    expect(await launcher.ensure(null), isFalse);
    await launcher.stopOwned();
  });

  group('tasklistNamesConnectived', () {
    test('matches connectived.exe CSV row', () {
      const out = '"connectived.exe","1234","Console","1","8,000 K"\r\n';
      expect(BackendLauncher.tasklistNamesConnectived(out), isTrue);
    });

    test('case-insensitive image name', () {
      const out = '"ConnectiveD.EXE","42","Console","1","1,000 K"';
      expect(BackendLauncher.tasklistNamesConnectived(out), isTrue);
    });

    test('unrelated image does not match', () {
      const out = '"notepad.exe","1234","Console","1","8,000 K"\r\n';
      expect(BackendLauncher.tasklistNamesConnectived(out), isFalse);
    });
    test('lookalike image names do not match', () {
      const out = '"connectived-malware.exe","42","Console","1","8,000 K"';
      expect(BackendLauncher.tasklistNamesConnectived(out), isFalse);
    });

    test('localized no-tasks output does not match', () {
      // DE/FR-style info lines: no quoted connectived row.
      expect(
          BackendLauncher.tasklistNamesConnectived(
              'INFO: Aucune tâche ne correspond.\r\n'),
          isFalse);
      expect(BackendLauncher.tasklistNamesConnectived(''), isFalse);
    });
  });

  group('daemonNameMatches', () {
    test('matches connectived paths and names', () {
      expect(BackendLauncher.daemonNameMatches('/opt/connective/connectived'),
          isTrue);
      expect(BackendLauncher.daemonNameMatches('connectived.exe'), isTrue);
    });
    test('rejects argv mentions that are not the binary itself', () {
      // PID-reuse shapes that the old substring check accepted:
      expect(BackendLauncher.daemonNameMatches('/usr/bin/vim'), isFalse);
      // Exact basename only: log files and lookalike names that
      // merely CONTAIN "connectived" must not qualify for SIGKILL.
      expect(
          BackendLauncher.daemonNameMatches('/tmp/connectived.log'), isFalse);
      expect(BackendLauncher.daemonNameMatches('/tmp/malware-connectived'),
          isFalse);
      expect(BackendLauncher.daemonNameMatches('connectived-evil'), isFalse);
      expect(BackendLauncher.daemonNameMatches(''), isFalse);
    });
  });

  group('parseCurrentVersion', () {
    test('trims and takes first line', () {
      expect(BackendLauncher.parseCurrentVersion('6.0.0\r\n'), '6.0.0');
      expect(BackendLauncher.parseCurrentVersion(' 1.2.3 \n'), '1.2.3');
    });

    test('empty content is null', () {
      expect(BackendLauncher.parseCurrentVersion(''), isNull);
      expect(BackendLauncher.parseCurrentVersion('\r\n'), isNull);
    });
  });
}
