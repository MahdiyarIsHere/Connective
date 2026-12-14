import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Launches and supervises the Go backend (connectived) for the desktop
/// app: if no daemon answers the socket, start the bundled (or
/// configured) binary; kill our child on app exit so no backend is ever
/// orphaned. An already-running daemon (second window, manual start) is
/// attached to, never duplicated.
class BackendLauncher {
  String? startupError;
  Process? _child;
  bool _stopping = false;

  /// Stop retries before the UI sends daemon.shutdown. An ensure already
  /// awaiting a probe or stale endpoint cleanup must not spawn on quit.
  void beginShutdown() => _stopping = true;

  /// Socket path the UI will use. Must mirror the daemon's
  /// `platform.SocketPath()` exactly, or the UI can never find its
  /// backend:
  /// - `CONNECTIVE_SOCK` wins (tests, portable layouts);
  /// - else `CONNECTIVE_DATA_DIR/connectived.sock` (the daemon honors
  ///   this override on every OS);
  /// - else the platform default: `%LOCALAPPDATA%\Connective` on
  ///   Windows (the daemon ignores $HOME there), `$HOME/.local/share`
  ///   elsewhere.
  static String socketPath() {
    final override = Platform.environment['CONNECTIVE_SOCK'];
    if (override != null && override.isNotEmpty) return override;
    final dataDir = Platform.environment['CONNECTIVE_DATA_DIR'];
    if (dataDir != null && dataDir.isNotEmpty) {
      return _join(dataDir, 'connectived.sock');
    }
    if (Platform.isWindows) {
      final base = Platform.environment['LOCALAPPDATA'] ??
          Platform.environment['USERPROFILE'] ??
          Platform.environment['HOME'] ??
          Directory.systemTemp.path;
      return _join(_join(base, 'Connective'), 'connectived.sock');
    }
    final home = Platform.environment['HOME'] ?? '/tmp';
    return '$home/.local/share/connective/connectived.sock';
  }

  /// Exists and (on POSIX) has an execute bit: a stale non-executable
  /// `connectived` file must not shadow a working PATH binary.
  static bool _isExecutableFile(File f) {
    try {
      if (!f.existsSync()) return false;
      if (Platform.isWindows) return true;
      return f.statSync().mode & 73 != 0; // any execute bit (0o111)
    } catch (_) {
      return false;
    }
  }

  static String _join(String a, String b) {
    final sep = Platform.pathSeparator;
    if (a.endsWith(sep)) return '$a$b';
    return '$a$sep$b';
  }

  /// First line of a `current.txt` version pointer, trimmed; null when
  /// empty. Pure — unit-tested.
  static String? parseCurrentVersion(String content) {
    final v = content.trim().split('\n').first.trim();
    return v.isEmpty ? null : v;
  }

  /// Installed-layout resolution via `<root>/current.txt`: the exe runs
  /// from `<root>/versions/<ver>/connective.exe`, so the pointer is two
  /// levels up and the daemon sits in `versions/<ver>/` next to it.
  /// Falls back to a flat layout (`current.txt` beside the exe). Returns
  /// the daemon path only when it exists.
  static String? _backendViaCurrentTxt(String exeDir) {
    final candidates = <String>[
      '$exeDir${Platform.pathSeparator}current.txt',
      '$exeDir${Platform.pathSeparator}..${Platform.pathSeparator}..${Platform.pathSeparator}current.txt',
    ];
    for (final pointer in candidates) {
      try {
        final f = File(pointer);
        if (!f.existsSync()) continue;
        final ver = parseCurrentVersion(f.readAsStringSync());
        if (ver == null) continue;
        // Root = the directory holding versions/: pointer's grandparent
        // for the two-levels-up layout, exeDir for the flat layout.
        final root =
            pointer.contains('..') ? File(exeDir).parent.parent.path : exeDir;
        for (final name in ['connectived.exe', 'connectived']) {
          final cand =
              '$root${Platform.pathSeparator}versions${Platform.pathSeparator}$ver${Platform.pathSeparator}$name';
          if (File(cand).existsSync()) return cand;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Backend binary resolution: explicit path, sibling of the Flutter
  /// executable (bundled layout), installed-layout `current.txt`, then
  /// PATH.
  static String? resolveBackend([String? explicit]) {
    if (explicit != null && explicit.isNotEmpty) {
      final f = File(explicit);
      if (f.existsSync()) return f.path;
    }
    try {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      for (final name in ['connectived', 'connectived.exe']) {
        final f = File('$exeDir/$name');
        if (_isExecutableFile(f)) return f.path;
      }
      final viaPointer = _backendViaCurrentTxt(exeDir);
      if (viaPointer != null) return viaPointer;
    } catch (_) {}
    // Standard install root: covers a UI binary copied/symlinked away
    // from its bundle (the daemon is not on PATH in the RPM layout).
    for (final cand in [
      '/opt/connective/current/connectived',
      '/opt/connective/connectived',
    ]) {
      if (_isExecutableFile(File(cand))) return cand;
    }
    try {
      final which = Process.runSync(
          Platform.isWindows ? 'where' : 'which', ['connectived']);
      if (which.exitCode == 0) {
        // `where` emits CRLF lines; trim each candidate.
        for (final line in (which.stdout as String).split('\n')) {
          final out = line.trim();
          if (out.isNotEmpty) return out;
        }
      }
    } catch (_) {}
    return null;
  }

  /// True when `tasklist` CSV output names connectived for the queried
  /// PID. The no-match output ("INFO: No tasks...") returns false.
  /// Pure — unit-tested.
  static bool tasklistNamesConnectived(String out) {
    for (final line in out.split('\n')) {
      final t = line.trim().toLowerCase();
      // Exact quoted image name only: a prefix match also qualified
      // lookalikes ("connectived-malware.exe") for termination.
      if (t.startsWith('"connectived.exe","') ||
          t.startsWith('"connectived","')) {
        return true;
      }
    }
    return false;
  }

  /// Platform-dispatching daemon identity check for [pid].
  static bool pidIsConnectived(int pid) => Platform.isWindows
      ? _pidIsConnectivedWindows(pid)
      : pidIsConnectivedLinux(pid);

  /// Windows identity check for a pid-file PID: `tasklist` must report
  /// the image as connectived.exe. Without this, PID reuse after a
  /// crash would let `forceStop` hard-kill an unrelated process
  /// (Windows `killPid` is TerminateProcess — no signal grace).
  static bool _pidIsConnectivedWindows(int pid) {
    try {
      final r = Process.runSync('tasklist', [
        '/FI',
        'PID eq $pid',
        '/FO',
        'CSV',
        '/NH',
      ]);
      if (r.exitCode != 0) return false;
      return tasklistNamesConnectived(r.stdout as String);
    } catch (_) {
      return false;
    }
  }

  /// Linux identity check for a pid-file PID: the process exe (or, if
  /// the exe link is unreadable, argv[0]) must BE connectived. A
  /// substring match over the whole cmdline let a stale pid reused by
  /// e.g. `vim .../connectived.log` qualify for SIGTERM/SIGKILL on the
  /// cleanup path.
  /// True when a path/name's basename is a connectived binary name.
  /// Pure — unit-tested.
  static bool daemonNameMatches(String pathOrName) {
    final base = pathOrName.split('/').last.split('\\').last.toLowerCase();
    // Exact basename only. The old contains() matched log files
    // ("connectived.log") and lookalikes ("malware-connectived")
    // left behind by PID reuse — qualifying them for SIGKILL.
    return base == 'connectived' || base == 'connectived.exe';
  }

  static bool pidIsConnectivedLinux(int pid) {
    try {
      final exe = Link('/proc/$pid/exe').targetSync();
      return daemonNameMatches(exe);
    } catch (_) {
      try {
        final cmd = File('/proc/$pid/cmdline').readAsStringSync();
        return daemonNameMatches(cmd.split('\x00').first);
      } catch (_) {
        return false;
      }
    }
  }

  /// True when [pid] currently exists (Linux /proc; Windows tasklist).
  /// A zombie counts as dead: detached daemon children are never
  /// reaped by Dart, so their /proc entry lingers after exit (visible
  /// as `[connective] <defunct>` in ps) and would otherwise make every
  /// quit poll wait out its full timeout.
  static bool pidAlive(int pid) {
    if (Platform.isWindows) return _pidIsConnectivedWindows(pid);
    try {
      if (!Directory('/proc/$pid').existsSync()) return false;
      final stat = File('/proc/$pid/stat').readAsStringSync();
      final state = stat.split(')').last.trim().split(' ').first;
      return state != 'Z';
    } catch (_) {
      return Directory('/proc/$pid').existsSync();
    }
  }

  static Future<bool> socketAlive(String path) async {
    try {
      final s = await Socket.connect(
          InternetAddress(path, type: InternetAddressType.unix), 0,
          timeout: const Duration(seconds: 1));
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Pid file the daemon writes next to its socket. Lets us stop an
  /// adopted daemon (one this process did not spawn) when the graceful
  /// IPC shutdown stalls.
  static String pidPath() => '${socketPath()}.pid';

  int? _readDaemonPid() {
    try {
      final f = File(pidPath());
      if (!f.existsSync()) return null;
      final pid = int.tryParse(f.readAsStringSync().trim());
      if (pid == null || pid <= 0) return null;
      // Guard against pid reuse: confirm the target really is
      // connectived before signalling it. This matters most on
      // Windows, where killPid is TerminateProcess with no grace —
      // a stale pid file + PID reuse would otherwise hard-kill an
      // unrelated process on the normal crash-recovery path.
      if (Platform.isWindows) {
        if (!_pidIsConnectivedWindows(pid)) return null;
      } else {
        if (!pidIsConnectivedLinux(pid)) return null;
      }
      return pid;
    } catch (_) {
      return null;
    }
  }

  /// Force-stop the daemon that answers [socketPath]: SIGTERM, wait for
  /// the socket to close, then SIGKILL (Windows: killPid is
  /// TerminateProcess immediately — identity was already verified in
  /// [_readDaemonPid], and graceful shutdown is the caller's IPC
  /// daemon.shutdown attempt before this fallback). Never touches a
  /// process that is not connectived.
  Future<void> forceStop() async {
    final pid = _readDaemonPid();
    final sock = socketPath();
    if (pid != null) {
      // Re-verify identity immediately before EVERY signal: the pid
      // was verified when read, but the SIGKILL below fires ~3s
      // later — a PID reused in that window (daemon exited, OS
      // recycled the pid) must never receive it. (The cleanup path
      // at _cleanupStaleEndpoint already re-verified before its
      // SIGKILL; forceStop now matches.)
      if (!pidIsConnectived(pid)) return;
      try {
        Process.killPid(pid, ProcessSignal.sigterm);
      } catch (_) {}
      for (var i = 0; i < 30; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (!await socketAlive(sock)) return;
      }
      if (!pidIsConnectived(pid)) return;
      try {
        Process.killPid(pid, ProcessSignal.sigkill);
      } catch (_) {
        if (pidIsConnectived(pid)) {
          try {
            Process.killPid(pid);
          } catch (_) {}
        }
      }
    }
    // Owned child fallback (pid file missing or unreadable).
    final c = _child;
    if (c != null && (Platform.isWindows || pidIsConnectived(c.pid))) {
      try {
        c.kill(ProcessSignal.sigkill);
      } catch (_) {
        try {
          c.kill();
        } catch (_) {}
      }
    }
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (!await socketAlive(sock)) return;
    }
  }

  /// Ensure a daemon answers; spawn one if needed. Returns true when the
  /// socket answers afterwards.
  ///
  /// On Android there is no daemon process to spawn: the Go mobile
  /// engine runs in-process behind the Kotlin VpnService layer (see
  /// AndroidBridge). Returns true immediately so the Android boot path
  /// proceeds to attach via channels.
  Future<bool>? _ensureInFlight;

  /// Single-flight ensure: overlapping callers (boot retry loop +
  /// manual reconnect racing) previously each ran cleanup+spawn
  /// and competed — one cleanup could unlink the endpoint the
  /// other's fresh daemon had just bound. All concurrent callers
  /// now share one attempt.
  Future<bool> ensure(String? explicitPath) {
    if (_stopping) return Future.value(false);
    if (Platform.isAndroid) return Future.value(true);
    final inFlight = _ensureInFlight;
    if (inFlight != null) return inFlight;
    final f = _ensureInner(explicitPath);
    _ensureInFlight = f;
    return f.whenComplete(() {
      if (identical(_ensureInFlight, f)) _ensureInFlight = null;
    });
  }

  bool starting = false;

  // connectived rejects paths over 100 UTF-8 bytes before binding AF_UNIX.
  static bool socketPathTooLong(String path) => utf8.encode(path).length > 100;

  Future<bool> _ensureInner(String? explicitPath) async {
    final sock = socketPath();
    startupError = null;
    if (socketPathTooLong(sock)) {
      startupError = 'Backend socket path is too long. Set CONNECTIVE_DATA_DIR '
          'or CONNECTIVE_SOCK to a shorter path.';
      return false;
    }
    if (await socketAlive(sock)) {
      starting = false;
      return true;
    }
    // Reconciliation runs before IPC binds and may require several system
    // prompts. Let the UI retry without launching a competing daemon or
    // removing the pidfile that holds its instance lock.
    if (_stopping) return false;
    if (starting &&
        _child != null &&
        (Platform.isWindows || pidIsConnectived(_child!.pid))) {
      startupError = 'Waiting for system authorization and VPN cleanup…';
      return false;
    }
    starting = false;
    // Stale endpoint from a crashed daemon: remove it so the fresh spawn
    // can bind, and never spawn a second daemon while one is alive.
    final safeToSpawn = await _cleanupStaleEndpoint(sock);
    if (_stopping) return false;
    if (!safeToSpawn) {
      // A live/replacement daemon owns the endpoint now (or the
      // old one refused to die): never spawn a competitor.
      return socketAlive(sock);
    }
    final bin = resolveBackend(explicitPath);
    if (bin == null) return false;
    final Process child;
    int? exitCode;
    try {
      // A normal Windows child exposes exitCode and retires its process
      // handle on exit. A detached Process.kill would target a recycled PID.
      child = await Process.start(bin, [],
          mode: Platform.isWindows
              ? ProcessStartMode.normal
              : ProcessStartMode.detached);
      _child = child;
      if (Platform.isWindows) {
        unawaited(child.stdout.drain<void>().catchError((_) {}));
        unawaited(child.stderr.drain<void>().catchError((_) {}));
        unawaited(child.exitCode.then((code) {
          exitCode = code;
          if (identical(_child, child)) _child = null;
        }));
      }
    } on ProcessException catch (e) {
      startupError = 'Could not start connectived: ${e.message}';
      return false;
    }
    // Secret Service may prompt for up to 45 seconds before IPC binds.
    final protected = Platform.isLinux &&
        await File(_join(File(sock).parent.path, 'keyring.id')).exists();
    for (var i = 0; i < (protected ? 255 : 50); i++) {
      if (_stopping) return false;
      await Future.delayed(const Duration(milliseconds: 200));
      if (await socketAlive(sock)) return true;
      if (Platform.isWindows ? exitCode != null : !pidAlive(child.pid)) break;
    }
    starting =
        Platform.isWindows ? exitCode == null : pidIsConnectived(child.pid);
    if (starting) {
      startupError = 'Waiting for system authorization and VPN cleanup…';
    } else if (protected) {
      startupError =
          'Could not open protected records. Unlock your desktop keyring, check secret-tool and retry.';
    } else {
      startupError = 'connectived exited before opening its socket'
          '${exitCode == null ? '' : ' (exit code $exitCode)'}. Check the backend logs.';
    }
    return await socketAlive(sock);
  }

  /// Remove a dead socket/pid pair left by a crashed daemon. A live
  /// daemon is never touched (socketAlive was checked by the caller).
  /// A still-running connectived with a dead socket is terminated AND
  /// waited on (SIGKILL escalation if it ignores SIGTERM, identity
  /// re-verified first) before the endpoint files are unlinked and a
  /// replacement is spawned — unlinking under a live daemon let the
  /// old process's exit cleanup delete the NEW daemon's endpoint.
  /// Returns true when the endpoint files are clear for a fresh
  /// spawn. False means a live daemon still owns (or has just
  /// reclaimed) the endpoint: unlinking then would delete the NEW
  /// daemon's socket/pid from under it — the race behind "stale
  /// cleanup deletes socket/pid while daemon alive".
  Future<bool> _cleanupStaleEndpoint(String sock) async {
    int? pid;
    String? pidContentAtStart;
    try {
      final pf = File(pidPath());
      if (pf.existsSync()) pidContentAtStart = pf.readAsStringSync();
      pid = _readDaemonPid();
    } catch (_) {}
    if (pid != null) {
      try {
        Process.killPid(pid, ProcessSignal.sigterm);
      } catch (_) {}
      var alive = true;
      for (var i = 0; i < 20 && alive; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        alive = pidAlive(pid);
      }
      if (alive && pidIsConnectived(pid)) {
        try {
          Process.killPid(pid, ProcessSignal.sigkill);
        } catch (_) {}
        for (var i = 0; i < 20 && alive; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          alive = pidAlive(pid);
        }
      }
      if (alive) {
        // Still running after SIGTERM+SIGKILL waits: its exit
        // cleanup (or a replacement it attracts) must not race
        // our unlink. Leave the endpoint alone.
        return false;
      }
    }
    // Re-verify ownership immediately before unlinking: if the
    // socket answers again or the pidfile content changed, a
    // replacement daemon claimed the endpoint during cleanup.
    if (await socketAlive(sock)) return false;
    try {
      final pf = File(pidPath());
      final now = pf.existsSync() ? pf.readAsStringSync() : null;
      if (now != pidContentAtStart) return false;
    } catch (_) {}
    try {
      final s = File(sock);
      if (s.existsSync()) s.deleteSync();
    } catch (_) {}
    try {
      final p = File(pidPath());
      if (p.existsSync()) p.deleteSync();
    } catch (_) {}
    return true;
  }

  /// Stop a daemon WE started (never touch foreign ones).
  Future<void> stopOwned() async {
    beginShutdown();
    // Process.start may still be returning its child when Quit is pressed.
    await _ensureInFlight;
    final c = _child;
    _child = null;
    if (c == null) return;
    if (Platform.isWindows) {
      // The listener closes just before graceful exit. Allow the daemon
      // to finish removing its endpoint before resorting to TerminateProcess.
      try {
        await c.exitCode.timeout(const Duration(milliseconds: 500));
      } on TimeoutException {
        if (c.kill()) {
          await c.exitCode
              .timeout(const Duration(seconds: 2), onTimeout: () => -1);
        }
      } catch (_) {}
      return;
    }
    // POSIX children are detached. Recheck identity before each signal.
    final pid = c.pid;
    if (!pidIsConnectived(pid)) return;
    try {
      c.kill(); // SIGTERM on POSIX
    } catch (_) {}
    var alive = true;
    for (var i = 0; i < 30 && alive; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      alive = pidAlive(pid);
    }
    if (alive && pidIsConnectived(pid)) {
      try {
        Process.killPid(pid, ProcessSignal.sigkill);
      } catch (_) {
        try {
          c.kill(ProcessSignal.sigkill);
        } catch (_) {}
      }
    }
  }
}
