import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'l10n/app_localizations.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'models/connection_state.dart';
import 'android_new/screens/dashboard_screen.dart';
import 'android_new/screens/settings_screen.dart';
import 'android_new/screens/updates_screen.dart';
import 'pages/android_debug_page.dart';
import 'pages/dashboard_page.dart';
import 'pages/routing_page.dart';
import 'pages/settings_page.dart';
import 'stitch/live_state.dart';
import 'stitch/pages/logs_page.dart' as stitch_logs;
import 'stitch/widgets/common.dart' show DesktopFrame;
import 'stitch/widgets/tab_lift.dart';
import 'services/android_bridge.dart';
import 'services/android_update_service.dart';
import 'services/backend_launcher.dart';
import 'services/first_run.dart';
import 'widgets/setup.dart';
import 'services/debug_log_store.dart';
import 'services/notifier.dart';
import 'state/app_store.dart';
import 'theme/connective_theme.dart';
import 'widgets/common.dart';
import 'widgets/app_preferences.dart';
import 'widgets/desktop_commands.dart';

/// Connective entrypoint. The UI owns presentation only; all networking
/// truth comes from connectived over IPC (docs/IPC_CONTRACT.md) on
/// desktop, or from the in-process Go mobile engine via the Kotlin
/// VpnService layer (docs/ANDROID_PROTOTYPE.md) on Android.
final BackendLauncher _launcher = BackendLauncher();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    await _bootAndroid();
    return;
  }
  final fresh = await FirstRun.check();
  final store = AppStore();
  await Notifier.init();
  await _initDesktop(store);
  await _bootBackend(store);
  await store.startInsights();
  runApp(ConnectiveApp(store: store, launcher: _launcher, welcome: fresh));
  unawaited(store.connectOnLaunch());
}

/// Android boot: attach to the Kotlin service over channels, load
/// everything from the Go engine and run the phone layout. The dashboard
/// handles launch connection after app unlock and pending shortcuts.
Future<void> _bootAndroid() async {
  final store = AppStore();
  final bridge = AndroidBridge();
  final fresh = await FirstRun.check(bridge: bridge);
  final debug = DebugLogStore(bridge: bridge, store: store);
  FlutterError.onError = (details) {
    debug.error('Flutter',
        'uncaught UI error: ${details.exceptionAsString().split('\n').first}');
  };
  debug.info('Flutter', 'app startup (Android)');
  store.client = bridge;
  try {
    await Notifier.init();
  } catch (_) {}
  try {
    await bridge.connect('android');
    debug.info('Flutter', 'backend channel attached');
    debug.attach();
    store.attachEvents();
    await store.refreshAll();
    debug.info('Flutter',
        'initial state=${store.connectionState} servers=${store.servers.length} subs=${store.subscriptions.length}');
    await store.refreshLogs();
    store.quitApp = () => bridge.closeApp();
  } catch (e) {
    debug.error('Flutter', 'boot failed: $e');
    store.lastError = 'Could not reach the VPN service. Restart the app. ($e)';
  }
  await store.startInsights();
  runApp(ConnectiveAndroidApp(
      store: store, bridge: bridge, debug: debug, welcome: fresh));
}

Future<void> _bootBackend(AppStore store) async {
  // Start (or attach to) the backend first; the UI cannot work without it.
  final sock = BackendLauncher.socketPath();
  store.ensureBackend = () => _launcher.ensure(null);
  final ok = await _launcher.ensure(null);
  if (!ok) {
    store.backendStartupFailed(
        sock,
        _launcher.startupError ??
            'Backend not found: place connectived next to the app or on PATH.',
        retry: _launcher.starting);
    return;
  }
  for (var i = 0; i < 10; i++) {
    try {
      await store.boot(sock);
      return;
    } catch (_) {
      await Future.delayed(const Duration(seconds: 1));
    }
  }
  // Boot visible without backend; pages show reconnect guidance.
  store.backendStartupFailed(sock, 'Could not reach connectived. Retrying…',
      retry: true);
}

/// Desktop integration: window behavior and owned-close. Runs only in
/// the real app, never in widget tests. Each block fails INDEPENDENTLY
/// and LOUDLY (bug43): previously one catch swallowed everything —
/// a failed title call skipped setPreventClose (window destroyed on
/// close, daemon orphaned) and a failed autostart setup was invisible.
Future<void> _initDesktop(AppStore store) async {
  try {
    await windowManager.ensureInitialized();
    await windowManager.setTitle('Connective');
    // The Stitch cockpit is a wide desktop layout (bento grid +
    // fixed dial): 900px wide overflowed its rows. 1180 keeps every
    // panel's designed proportions intact.
    await windowManager.setMinimumSize(const Size(1180, 720));
  } catch (e) {
    debugPrint('desktop window setup failed: $e');
    store.lastError = 'Window setup failed: $e';
  }
  try {
    // Route X, Alt+F4 and taskbar Close through our tray or shutdown path.
    await windowManager.setPreventClose(true);
  } catch (e) {
    debugPrint('setPreventClose failed: $e');
    store.lastError = 'Could not own the window close gesture: $e';
  }
  try {
    // launch_at_startup writes the Run value verbatim on Windows:
    // the default install root (C:\Program Files\...) contains
    // spaces, so the path must arrive pre-quoted or the entry
    // truncates at the first space and never launches.
    launchAtStartup.setup(
      appName: 'connective',
      appPath: Platform.isWindows
          ? '"${Platform.resolvedExecutable}"'
          : Platform.resolvedExecutable,
    );
    // The Windows runner migrates versioned paths before Dart starts,
    // preserving the user's StartupApproved setting.
    if (!Platform.isWindows && await launchAtStartup.isEnabled()) {
      await launchAtStartup.enable();
    }
  } catch (e) {
    debugPrint('launch-on-login setup failed: $e');
    store.lastError = 'Launch-on-login registration failed: $e';
  }
  store.notifyListeners();
}

/// Only hide a window the user can restore through the tray menu.
bool canHideToTray({
  required bool trayMode,
  required bool trayActive,
  required bool menuReady,
}) =>
    trayMode && trayActive && menuReady;

/// The tray context-menu items: Show app / Connect|Disconnect /
/// Exit, always all present. Pure builder (callbacks injected) so
/// the menu contract is unit-testable without a platform tray —
/// a click that showed "no options menu" was the mouse-down
/// handler showing the window instead of popping this menu.
List<MenuItem> buildTrayMenuItems({
  required bool connected,
  required void Function() onShowApp,
  required void Function() onToggleConnection,
  required void Function() onExit,
}) =>
    [
      MenuItem(key: 'show_app', label: 'Show app', onClick: (_) => onShowApp()),
      MenuItem(
          key: 'toggle_connection',
          label: connected ? 'Disconnect' : 'Connect',
          onClick: (_) => onToggleConnection()),
      MenuItem.separator(),
      MenuItem(key: 'exit_app', label: 'Exit', onClick: (_) => onExit()),
    ];

class ConnectiveApp extends StatefulWidget {
  final AppStore store;
  final BackendLauncher? launcher;

  final bool welcome;
  const ConnectiveApp(
      {super.key, required this.store, this.launcher, this.welcome = false});

  @override
  State<ConnectiveApp> createState() => _ConnectiveAppState();
}

class _ConnectiveAppState extends State<ConnectiveApp>
    with WindowListener, TrayListener {
  final _index = ValueNotifier<int>(0);

  /// One live adapter shared by all four Stitch pages (each page's own
  /// sidebar/header reads it; navigation switches the mounted page).
  late final StitchLiveState _stitchState = StitchLiveState(widget.store);

  bool _trayActive = false;
  bool _trayMenuReady = false;
  late Future<void> _traySetup;
  bool _trayConnected = false;
  bool _trayHasSession = false;

  /// Tray Exit, Ctrl+Q, updates and system signals always request a full quit.
  bool _closing = false;
  bool _compact = false;
  Rect? _normalBounds;
  bool _wasMaximized = false, _wasPinned = false, _resizing = false;
  Future<void> _toggleCompact() async {
    if (_resizing) return;
    _resizing = true;
    try {
      if (_compact) {
        await windowManager.setAlwaysOnTop(_wasPinned);
        await windowManager.setMinimumSize(const Size(1180, 720));
        if (_normalBounds != null) {
          await windowManager.setBounds(_normalBounds!);
        }
        if (_wasMaximized) await windowManager.maximize();
        if (mounted) setState(() => _compact = false);
      } else {
        _wasMaximized = await windowManager.isMaximized();
        _wasPinned = await windowManager.isAlwaysOnTop();
        if (_wasMaximized) await windowManager.unmaximize();
        _normalBounds = await windowManager.getBounds();
        if (!mounted) return;
        setState(() => _compact = true);
        await windowManager.setMinimumSize(const Size(360, 110));
        await windowManager.setSize(const Size(440, 140));
        await windowManager.setAlwaysOnTop(true);
      }
    } finally {
      _resizing = false;
    }
  }

  /// OS signal subscriptions (logout / kill / session teardown). They
  /// route through the same quit routine so the tunnel never outlives
  /// the UI.
  final List<StreamSubscription<ProcessSignal>> _signalSubs = [];

  /// Root navigator key: dialogs must be shown from the Navigator's
  /// context (inside MaterialApp), never from this State's own context,
  /// which sits ABOVE MaterialApp and has no Navigator or
  /// MaterialLocalizations (that was the Bug 4 null-check crash that
  /// left Connect hanging forever).
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    _lastTheme = widget.store.settings.theme;
    widget.store.quitApp = _quit;
    final launcher = widget.launcher;
    if (launcher != null) {
      widget.store.ensureBackend = () => launcher.ensure(null);
    }
    widget.store.addListener(_onStoreChanged);
    windowManager.addListener(this);
    // Shell-owned preferences surfaced through the live adapter:
    // launch-on-login lives in the store/notifier, minimize-to-tray
    // is a window behavior persisted locally.
    // Serialize startup and toggles so Close can wait for the icon and menu.
    _traySetup = _loadTrayPref();
    _stitchState.onTrayModeChanged = (enabled) {
      _stitchState.trayMode = enabled;
      _traySetup = _traySetup.then((_) => _setTrayMode(enabled));
    };
    _stitchState.onLaunchOnLoginChanged =
        (v) => widget.store.setLaunchOnLogin(v);
    _stitchState.onSidebarExpandedChanged = _setSidebarExpanded;
    unawaited(_loadSidebarPref());
    unawaited(widget.store.refreshLoginState());
    // A logout, `kill` or session teardown must take the tunnel down
    // with the UI, not leave connectived orphaned.
    //
    // Windows: watch NOTHING. Dart throws SignalException when
    // listening for SIGTERM/SIGHUP there — and asynchronously, so a
    // try/catch around listen() does NOT contain it (it escapes into
    // the zone and crashes every widget test pumping this app; this
    // was the dominant Windows CI failure). A Windows GUI app receives
    // no console-control signals anyway.
    if (!Platform.isWindows) {
      for (final sig in const [
        ProcessSignal.sigterm,
        ProcessSignal.sigint,
        ProcessSignal.sighup,
      ]) {
        try {
          _signalSubs.add(sig.watch().listen((_) => _quit(), onError: (_) {}));
        } catch (_) {
          // A platform without this signal: skip it, others may work.
        }
      }
    }
  }

  @override
  void dispose() {
    for (final s in _signalSubs) {
      s.cancel();
    }
    widget.store.quitApp = null;
    widget.store.removeListener(_onStoreChanged);
    windowManager.removeListener(this);
    unawaited(_destroyTray());
    _stitchState.dispose();
    _index.dispose();
    // NOTE: the store is injected (owned by main/test), never disposed here.
    super.dispose();
  }

  String _lastTheme = '';

  void _onStoreChanged() {
    _stitchState.launchOnLoginState = widget.store.launchOnLogin;
    if (_trayActive && _trayNeedsUpdate) {
      _traySetup = _traySetup.then((_) => _syncTray());
    }
    final theme = widget.store.settings.theme;
    if (theme != _lastTheme) {
      _lastTheme = theme;
      if (mounted) setState(() {});
    }
  }

  /// The single desktop quit routine. Shows a non-interactive
  /// "Closing…" state, asks the daemon to tear down and exit, waits for
  /// the socket to disappear, and force-stops it if the graceful path
  /// stalls. Capped at ~10 seconds so a wedged helper can never block
  /// quitting forever.
  Future<void> _quit() async {
    if (_closing) return;
    _closing = true;
    // Closing our own socket looks exactly like a daemon drop: tell the
    // store so its auto-reconnect doesn't fight the quit.
    widget.store.quitInProgress = true;
    widget.launcher?.beginShutdown();
    if (mounted) setState(() {});
    // Let the closing frame paint before any teardown work.
    await Future<void>.delayed(const Duration(milliseconds: 80));

    final store = widget.store;
    final deadline = DateTime.now().add(const Duration(seconds: 10));

    try {
      await store.client
          .call('daemon.shutdown')
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      // Daemon already gone or busy; the safety net still covers it.
    }
    try {
      await store.client.close();
    } catch (_) {}

    final sock = BackendLauncher.socketPath();
    while (DateTime.now().isBefore(deadline)) {
      if (!await BackendLauncher.socketAlive(sock)) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (await BackendLauncher.socketAlive(sock)) {
      // Graceful shutdown stalled (elevated core, stuck helper): stop the
      // daemon by pid, then SIGKILL as the last resort.
      await widget.launcher?.forceStop();
    }
    await widget.launcher?.stopOwned();
    exit(0);
  }

  bool get _canHideToTray => canHideToTray(
        trayMode: _stitchState.trayMode == true,
        trayActive: _trayActive,
        menuReady: _trayMenuReady,
      );

  @override
  void onWindowClose() async {
    final trayRequested = _stitchState.trayMode == true;
    await _traySetup;
    if (!mounted || _closing) return;
    if (_canHideToTray) {
      await _hideToTray();
      return;
    }
    // Setup can fail and clear the preference while Close is waiting.
    // Keep the window visible so the error can be read without disconnecting.
    if (trayRequested || _stitchState.trayMode == true) return;
    await _quit();
  }

  @override
  void onWindowMinimize() async {
    if (!_restoring && !_closing && _canHideToTray) {
      await _hideToTray();
    }
  }

  // --- tray (optional, Settings → Minimize to system tray) ---

  /// Sidebar expansion persists like the tray preference: loaded at
  /// boot, saved on every toggle-button press. Headless/test
  /// environments just keep it as session state.
  Future<void> _loadSidebarPref() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _stitchState.sidebarExpanded = prefs.getBool('sidebarExpanded') ?? false;
      _stitchState.poke();
    } catch (_) {}
  }

  Future<void> _setSidebarExpanded(bool v) async {
    _stitchState.sidebarExpanded = v;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('sidebarExpanded', v);
    } catch (_) {}
    _stitchState.poke();
  }

  Future<void> _loadTrayPref() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted || _stitchState.trayMode != null) return;
      final v = prefs.getBool('minimizeToTray') ?? false;
      _stitchState.trayMode = v;
      if (v) await _initTray();
      if (mounted) _stitchState.poke();
    } catch (_) {
      // Headless/test: tray is optional desktop integration.
    }
  }

  Future<void> _setTrayMode(bool v) async {
    if (!mounted || _stitchState.trayMode != v) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('minimizeToTray', v);
    } catch (_) {}
    if (!mounted || _stitchState.trayMode != v) return;
    if (v) {
      await _initTray();
    } else {
      await _destroyTray();
    }
    if (mounted) _stitchState.poke();
  }

  bool get _connected =>
      ConnectionStates.isConnected(widget.store.connectionState);

  // Only a verified tunnel gets the protected icon. During recovery the
  // menu must still offer Disconnect, including after a failed retry.
  bool get _trayNeedsUpdate =>
      _trayConnected != _connected ||
      _trayHasSession !=
          ConnectionStates.hasSession(widget.store.connectionState);

  Future<void> _setTrayIcon(bool connected) async {
    final icon = connected ? 'tray-connected' : 'tray';
    final extension = Platform.isWindows ? 'ico' : 'png';
    await trayManager.setIcon('assets/$icon.$extension');
    _trayConnected = connected;
  }

  // Serialize with setup and teardown. The state can change while the native
  // icon is being installed, including during initial preference loading.
  Future<void> _syncTray() async {
    if (!mounted || !_trayActive || !_trayNeedsUpdate) return;
    try {
      while (mounted && _trayActive && _trayConnected != _connected) {
        await _setTrayIcon(_connected);
      }
    } catch (e) {
      debugPrint('Tray icon update failed: $e');
    }
    if (mounted) await _refreshTrayMenu();
  }

  Future<void> _initTray() async {
    if (_trayActive) return;
    var iconSet = false;
    var listenerAdded = false;
    try {
      await _setTrayIcon(_connected);
      iconSet = true;
      // AppIndicator has no tooltip method in tray_manager 0.5.x.
      if (!Platform.isLinux) await trayManager.setToolTip('Connective');
      if (!mounted) {
        await trayManager.destroy();
        return;
      }
      trayManager.addListener(this);
      listenerAdded = true;
      _trayActive = true;
      if (_trayConnected != _connected) {
        await _syncTray();
      } else {
        await _refreshTrayMenu();
      }
      if (!mounted) return;
      if (!_trayMenuReady) {
        throw StateError('tray menu failed to install');
      }
    } catch (e) {
      // Partial init must not leave a half-created icon behind, and
      // the failure must be VISIBLE (previously swallowed: icon
      // present, no menu, trayMode still on, window could hide
      // onto nothing). Roll back fully, reset the preference, and
      // surface the error where the user can see it.
      _trayActive = false;
      _trayMenuReady = false;
      if (listenerAdded) {
        try {
          trayManager.removeListener(this);
        } catch (_) {}
      }
      if (iconSet) {
        try {
          await trayManager.destroy();
        } catch (_) {}
      }
      if (!mounted) return;
      _stitchState.trayMode = false;
      widget.store.lastError =
          'System tray unavailable ($e) — minimize-to-tray turned off.';
      widget.store.notifyListeners();
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool('minimizeToTray', false);
      } catch (_) {}
    }
  }

  Future<void> _destroyTray() async {
    if (!_trayActive) return;
    _trayActive = false;
    _trayMenuReady = false;
    try {
      trayManager.removeListener(this);
      await trayManager.destroy();
    } catch (_) {}
  }

  Future<void> _refreshTrayMenu() async {
    if (!_trayActive) return;
    _trayHasSession = ConnectionStates.hasSession(widget.store.connectionState);
    try {
      await trayManager.setContextMenu(Menu(
          items: buildTrayMenuItems(
        connected: _trayHasSession,
        onShowApp: _showWindow,
        onToggleConnection: () => widget.store.toggleConnection(),
        onExit: _quit,
      )));
      if (_trayActive) _trayMenuReady = true;
    } catch (e) {
      if (!mounted || !_trayActive) return;
      // Menu-less tray must never count as hideable: _trayMenuReady
      // gates every hide path, and init treats this as init failure.
      _trayMenuReady = false;
      if (!_closing) _showWindow();
      widget.store.lastError = 'Tray menu unavailable: $e';
      widget.store.notifyListeners();
    }
  }

  Future<void> _hideToTray() async {
    try {
      await windowManager.hide();
    } catch (_) {}
  }

  bool _restoring = false;

  void _showWindow() {
    unawaited(_restoreWindow());
  }

  Future<void> _restoreWindow() async {
    if (_restoring || _closing) return;
    _restoring = true;
    try {
      // GTK may remap the window with its old iconified state. Ignore
      // that minimize event while the compositor processes deiconify.
      await windowManager.show();
      if (Platform.isLinux) await windowManager.restore();
      await windowManager.focus();
      if (Platform.isLinux) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    } catch (e) {
      debugPrint('Tray restore failed: $e');
    } finally {
      _restoring = false;
    }
  }

  /// Left-click (and right-click) open the tray options menu —
  /// tray_manager's documented pattern is popUpContextMenu on
  /// mouse-down. Showing the window directly here meant a click
  /// produced no menu at all (user report). Linux hosts present
  /// the setContextMenu menu on right-click natively
  /// (popUpContextMenu is unsupported there and simply returns);
  /// the refresh keeps Connect/Disconnect current either way.
  /// Restoring the window is the menu's "Show app" item.
  Future<void> _popTrayMenu() async {
    await _refreshTrayMenu();
    if (!_trayMenuReady) {
      // No menu to pop: showing the window is the recoverable
      // fallback — a dead click on the tray icon strands nothing.
      _showWindow();
      return;
    }
    try {
      await trayManager.popUpContextMenu();
    } catch (_) {
      _showWindow();
    }
  }

  @override
  void onTrayIconMouseDown() => _popTrayMenu();

  @override
  void onTrayIconRightMouseDown() => _popTrayMenu();

  /// Maps the persisted `settings.theme` string to a [ThemeMode]. The
  /// desktop app ships both palettes; anything unrecognised stays dark,
  /// matching the historical default.
  ThemeMode _themeMode(String theme) {
    switch (theme) {
      case 'light':
        return ThemeMode.light;
      case 'system':
        return ThemeMode.system;
      default:
        return ThemeMode.dark;
    }
  }

  @override
  Widget build(BuildContext context) {
    // No store-wide ListenableBuilder here: it rebuilt the ENTIRE app
    // tree (all mounted pages, visible or Offstage) on every store
    // notification — including the ~1/s stats ticks of a connected
    // session. Pages subscribe to the store themselves. Keep their widget
    // instances stable during tab switches so only the frame moves.
    {
      void selectPage(int i) {
        _index.value = i;
        // Pages stay mounted once visited (scroll/focus survive), so
        // LogsPage.initState won't re-fire on revisit — pull fresh
        // logs on every entry.
        if (i == 3) widget.store.refreshLogs();
      }

      final pages = [
        DashboardPage(
            store: widget.store, state: _stitchState, onNavigate: selectPage),
        RoutingPage(
            store: widget.store, state: _stitchState, onNavigate: selectPage),
        SettingsPage(
            store: widget.store, state: _stitchState, onNavigate: selectPage),
        stitch_logs.LogsPage(state: _stitchState, onNavigate: selectPage),
      ];
      return ListenableBuilder(
          listenable: widget.store.insights,
          builder: (context, _) => MaterialApp(
                locale: preferredLocale(widget.store),
                navigatorKey: _navigatorKey,
                title: 'Connective',
                localizationsDelegates: const [
                  AppLocalizations.delegate,
                  GlobalMaterialLocalizations.delegate,
                  GlobalWidgetsLocalizations.delegate,
                  GlobalCupertinoLocalizations.delegate,
                ],
                supportedLocales: const [Locale('en'), Locale('fa')],
                theme: ConnectiveTheme.buildLightTheme(
                    accent: widget.store.insights.value('accent')),
                darkTheme: ConnectiveTheme.buildDarkTheme(
                    accent: widget.store.insights.value('accent')),
                themeMode: _themeMode(widget.store.settings.theme),
                themeAnimationDuration: ConnectiveMotion.themeSwitch,
                themeAnimationCurve: ConnectiveMotion.standard,
                builder: (context, child) =>
                    AppPreferences(widget.store, child!),
                debugShowCheckedModeBanner: false,
                home: SetupGate(
                    store: widget.store,
                    welcome: widget.welcome,
                    child: Focus(
                      autofocus: true,
                      child: CallbackShortcuts(
                        bindings: {
                          const SingleActivator(LogicalKeyboardKey.keyK,
                                  control: true):
                              () => showCommands(
                                  _navigatorKey.currentState!.overlay!.context,
                                  widget.store,
                                  selectPage,
                                  _toggleCompact),
                          const SingleActivator(LogicalKeyboardKey.keyM,
                              control: true): _toggleCompact,
                          const SingleActivator(LogicalKeyboardKey.keyD,
                              control: true): widget.store.toggleConnection,
                          const SingleActivator(LogicalKeyboardKey.keyQ,
                              control: true): _quit,
                        },
                        child: Stack(
                          children: [
                            Scaffold(
                              body: _compact
                                  ? CompactPanel(widget.store, _toggleCompact)
                                  : ValueListenableBuilder<int>(
                                      valueListenable: _index,
                                      builder: (context, index, child) =>
                                          DesktopFrame(
                                              currentIndex: index,
                                              state: _stitchState,
                                              onNavigate: selectPage,
                                              child: TabLift(
                                                  index: index, pages: pages)),
                                    ),
                            ),
                            if (_closing) const _ClosingOverlay(),
                          ],
                        ),
                      ),
                    )),
              ));
    }
  }
}

/// Non-interactive shutdown veil: the window stays visible while the
/// tunnel is torn down, but nothing can be clicked. Deliberately plain —
/// no spinner that implies an indefinite wait; the quit path is capped.
class _ClosingOverlay extends StatelessWidget {
  const _ClosingOverlay();

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Positioned.fill(
      child: AbsorbPointer(
        child: ColoredBox(
          color: t.scrim,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: ConnectiveTheme.s24,
                vertical: ConnectiveTheme.s16,
              ),
              decoration: BoxDecoration(
                color: t.surface,
                borderRadius: BorderRadius.circular(ConnectiveTheme.rLg),
                border: Border.all(
                    color: t.border, width: ConnectiveTheme.borderWidth),
              ),
              child: Text('Closing…', style: t.body),
            ),
          ),
        ),
      ),
    );
  }
}

/// Android shell: the new Stitch screens (Dashboard / Settings /
/// Updates) under a route-based Navigator mirroring their HTML links —
/// no bottom bar, each screen carries its own header. Backgrounding
/// the activity or recreating it never disconnects the VPN — the
/// VpnService owns the session. The explicit full-close path lives
/// in Updates → Maintenance → Close app: it disconnects the VPN,
/// stops the service, and removes the task.
class ConnectiveAndroidApp extends StatefulWidget {
  final AppStore store;
  final AndroidBridge bridge;
  final DebugLogStore debug;
  final bool welcome;

  const ConnectiveAndroidApp(
      {super.key,
      required this.store,
      required this.bridge,
      this.welcome = false,
      required this.debug});

  @override
  State<ConnectiveAndroidApp> createState() => _ConnectiveAndroidAppState();
}

class _ConnectiveAndroidAppState extends State<ConnectiveAndroidApp>
    with WidgetsBindingObserver {
  late final AndroidUpdateService _updates =
      AndroidUpdateService(bridge: widget.bridge);
  Timer? _hourlyUpdateTimer;

  // This State sits ABOVE the MaterialApp it builds, so
  // Navigator.of(context) finds no Navigator ancestor and the
  // Session Logs push silently threw (on-device 2026-12-10: the
  // AppBar session-logs button did nothing). Route via key instead.
  final _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Auto-check on launch (hourly timer covers the rest): the
    // dashboard banner can only appear if a check actually runs
    // without the user opening the Updates screen first.
    unawaited(_updates.loadPrefs().then((_) {
      if (_updates.autoCheck) _updates.check();
    }));
    unawaited(_maybeAutoSyncSubs());
    // Hourly background update checks while the process lives (the
    // service itself enforces the auto-check toggle + stale bound).
    _hourlyUpdateTimer = Timer.periodic(const Duration(hours: 1), (_) {
      if (_updates.autoCheck) _updates.check();
    });
  }

  Future<void> _maybeAutoSyncSubs() async {
    final store = widget.store;
    if (!store.insights.flag('migratedMobileSync')) {
      if (!await _updates.autoSyncEnabled()) {
        await store.updateSettings(
            store.settings.copyWith(updateOnStart: false, autoSyncSubs: false));
        if (store.lastError != null) return;
      }
      store.insights.set('migratedMobileSync', true);
    }
    await store.syncMobileSubscriptions(startup: true);
  }

  @override
  void dispose() {
    _hourlyUpdateTimer?.cancel();
    _updates.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.debug.info('Flutter', 'app resumed (VPN session untouched)');
    } else if (state == AppLifecycleState.paused) {
      widget.debug
          .info('Flutter', 'app paused (backgrounded; VPN keeps running)');
    }
  }

  void _openSessionLogs() {
    widget.debug.info('Flutter', 'session logs opened');
    _navigatorKey.currentState?.push(
      MaterialPageRoute(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('Session Logs')),
          body: SafeArea(
            child: AndroidDebugPage(
              debug: widget.debug,
              fetchInfo: widget.bridge.debugInfo,
              onExport: widget.bridge.debugExport,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _closeApp() async {
    final ok = await showConnectiveDialog<bool>(
          context: _navigatorKey.currentState!.overlay!.context,
          builder: (c) => AlertDialog(
            title: const Text('Close Connective?'),
            content: const Text(
                'This disconnects the VPN and stops the app completely.'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: const Text('Cancel')),
              FilledButton(
                  onPressed: () => Navigator.pop(c, true),
                  child: const Text('Close app')),
            ],
          ),
        ) ??
        false;
    if (ok) {
      try {
        widget.store.quitInProgress = true;
        await widget.bridge.closeApp();
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
        listenable: widget.store.insights,
        builder: (context, _) => MaterialApp(
              locale: preferredLocale(widget.store),
              navigatorKey: _navigatorKey,
              title: 'Connective',
              localizationsDelegates: const [
                AppLocalizations.delegate,
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              supportedLocales: const [Locale('en'), Locale('fa')],
              theme: ConnectiveTheme.buildLightTheme(),
              darkTheme: ConnectiveTheme.buildDarkTheme(
                  accent: widget.store.insights.value('accent')),
              // Dark-forced: the android_new palette (AppColors/AppText) is
              // a fixed dark design; ThemeMode.system rendered Material
              // widgets (AppBar, dialogs) in light while every screen stayed
              // dark. A real light palette for android_new is future work —
              // until then dark is the honest single theme here.
              themeMode: ThemeMode.dark,
              debugShowCheckedModeBanner: false,
              builder: (context, child) {
                final t = ConnectiveTheme.of(context);
                return AnnotatedRegion<SystemUiOverlayStyle>(
                  value: ConnectiveTheme.systemUiOverlay(t),
                  child: AppPreferences(
                      widget.store, child ?? const SizedBox.shrink()),
                );
              },
              initialRoute: '/',
              onGenerateRoute: (settings) {
                switch (settings.name) {
                  case '/settings':
                    return MaterialPageRoute(
                      builder: (_) => SettingsScreen(
                        store: widget.store,
                        bridge: widget.bridge,
                        updateService: _updates,
                        onOpenSessionLogs: _openSessionLogs,
                      ),
                      settings: settings,
                    );
                  case '/updates':
                    return MaterialPageRoute(
                      builder: (_) => UpdatesScreen(
                        store: widget.store,
                        bridge: widget.bridge,
                        updateService: _updates,
                        onCloseApp: _closeApp,
                        openedFromSettings: settings.arguments == true,
                      ),
                      settings: settings,
                    );
                  case '/':
                  default:
                    return MaterialPageRoute(
                      builder: (_) => SetupGate(
                          store: widget.store,
                          welcome: widget.welcome,
                          child: DashboardScreen(
                            store: widget.store,
                            bridge: widget.bridge,
                            updateService: _updates,
                          )),
                      settings: settings,
                    );
                }
              },
            ));
  }
}
