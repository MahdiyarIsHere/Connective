import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:file_picker/file_picker.dart';
import '../../pages/tools_page.dart';
import '../../l10n/labels.dart';
import '../../components/undo_delete.dart';
import '../../components/server_dialogs.dart';
import '../../components/subscription_card.dart' show subscriptionMenu;
import '../../widgets/app_preferences.dart';
import '../../widgets/appearance_editor.dart';
import '../../widgets/server_order.dart';
import '../../widgets/server_sources.dart';
import '../../services/clipboard.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/connection_state.dart';
import '../../models/server.dart';
import '../../models/subscription.dart';
import '../../services/android_bridge.dart';
import '../../services/android_update_service.dart';
import '../../state/app_store.dart';
import '../../utils/country.dart';
import '../../widgets/common.dart' as core_widgets;
import '../../widgets/dial_feedback.dart';
import '../../widgets/flip_stat.dart';

import '../theme/app_tokens.dart';
import '../widgets/common.dart';
import '../widgets/vpn_robot.dart';
import '../../widgets/server_test_menu.dart';

enum _ServerStatus { healthy, degraded, offline, untested }

class _Server {
  const _Server({
    required this.id,
    required this.name,
    required this.ms,
    required this.downloadLabel,
    required this.status,
    required this.flag,
    required this.detail,
    required this.favorite,
  });
  final String id;
  final String name;
  final String ms;
  final String downloadLabel;
  final _ServerStatus status;
  final FlagKind flag;
  final String detail;
  final bool favorite;
}

class _ServerGroup {
  _ServerGroup(this.subscription);

  final Subscription? subscription;
  // The subscription test includes every server, even when the visible
  // rows are filtered or collapsed.
  final ids = <String>[];
  final visible = <Server>[];
}

/// Dashboard (stitch_project_interface_redesign(7)) — home / cockpit.
/// Live-wired: every value reads from [AppStore], every control calls
/// the store; the port's shapes/copy stay verbatim.
class DashboardScreen extends StatefulWidget {
  const DashboardScreen(
      {super.key, required this.store, this.bridge, this.updateService});

  final AppStore store;
  final AndroidBridge? bridge;

  /// When set, an available update (found by the auto-check) shows
  /// an install banner directly on the dashboard instead of being
  /// discoverable only on the Updates screen.
  final AndroidUpdateService? updateService;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  AppStore get store => widget.store;

  bool _settingsOpen = false;
  bool _addOpen = false;
  final _collapsedMatches = <String>{};
  final _search = TextEditingController();
  String get _searchQuery => _search.text.trim();

  String? _toast;
  String? _dismissedUpdate;
  Timer? _toastTimer;
  int _toastSeq = 0;
  String _versionLabel = 'v6.1.5';

  final ValueNotifier<Offset?> _pointer = ValueNotifier<Offset?>(null);
  final ScrollController _serverScroll = ScrollController();
  final TextEditingController _importController = TextEditingController();

  // --- live derivations (store is the truth; no local mirror state) ---

  bool get _isConnected => ConnectionStates.isConnected(store.connectionState);
  bool get _toggling => ConnectionStates.isBusy(store.connectionState);
  String get _pendingStatus => switch (store.connectionState) {
        ConnectionStates.unknown => context.l10n.statusLoading,
        ConnectionStates.reconnecting => context.l10n.statusReconnecting,
        ConnectionStates.disconnecting => context.l10n.statusDisconnecting,
        _ => context.l10n.statusConnecting,
      };
  VpnRobotVisualState get _robotState => _toggling
      ? VpnRobotVisualState.connecting
      : _isConnected
          ? VpnRobotVisualState.connected
          : VpnRobotVisualState.disconnected;

  Server? get _headline {
    final a = store.activeServer ?? store.selectedServer;
    if (a != null) return a;
    for (final srv in store.servers) {
      if (!srv.isInfoEntry) return srv;
    }
    return null;
  }

  String _rowName(Server s) => store.private
      ? '••••'
      : core_widgets.ServerNameText.renderString(
          stripLeadingFlag(s.displayName)
              .replaceAll('⭐️', '⭐')
              .replaceAll('♾️', '♾'),
        );

  String get _activeNode {
    final s = _headline;
    return s == null ? tr(context, 'No server', 'بدون سرور') : _rowName(s);
  }

  String get _activeMs {
    final h = store.headerLatency;
    if (h.isNotEmpty) return h;
    return _headline?.latencyLabel ?? 'n/a';
  }

  FlagKind get _activeFlag =>
      store.private ? FlagKind.unknown : _flagOf(_headline);

  static FlagKind _flagOf(Server? s) {
    if (s == null) return FlagKind.unknown;
    final code = countryCodeOf(country: s.country, displayName: s.displayName);
    return switch (code) {
      'nl' => FlagKind.nl,
      'tr' => FlagKind.tr,
      'de' => FlagKind.de,
      'jp' => FlagKind.jp,
      _ => FlagKind.unknown,
    };
  }

  static String _rate(int bps) {
    if (bps <= 0) return '0 B/s';
    if (bps < 1024) return '$bps B/s';
    if (bps < 1024 * 1024) return '${(bps / 1024).toStringAsFixed(1)} KB/s';
    return '${(bps / 1048576).toStringAsFixed(1)} MB/s';
  }

  static String _duration(int ms) {
    final s = ms ~/ 1000;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    if (h > 0) return '${h}h ${m.toString().padLeft(2, '0')}m';
    if (m > 0) return '${m}m ${sec.toString().padLeft(2, '0')}s';
    return '${sec}s';
  }

  String get _down => _isConnected ? _rate(store.stats.downRate) : '0 B/s';
  String get _up => _isConnected ? _rate(store.stats.upRate) : '0 B/s';
  String get _time =>
      _isConnected ? _duration(store.stats.durationMs) : '0m 0s';

  _Server _row(Server srv) => _Server(
        id: srv.id,
        name: _rowName(srv),
        downloadLabel: srv.downloadLabel,
        ms: srv.latencyMs < 0 ? '---' : '${srv.latencyMs}',
        status: srv.health == 'unhealthy'
            ? _ServerStatus.offline
            : srv.health == 'degraded'
                ? _ServerStatus.degraded
                : srv.health == 'healthy'
                    ? _ServerStatus.healthy
                    : _ServerStatus.untested,
        flag: store.private ? FlagKind.unknown : _flagOf(srv),
        detail: store.private
            ? srv.protocol
            : '${store.insights.score(srv, store.serverSort) ?? '—'}/100 · '
                '${srv.protocol.toUpperCase()} · ${srv.transport != 'tcp' ? '${srv.transport.toUpperCase()} · ' : ''}${srv.address}',
        favorite: srv.favorite,
      );

  @override
  void initState() {
    super.initState();
    store.addListener(_onStore);
    _loadVersion();
    if (widget.bridge != null) {
      actions.setMethodCallHandler((_) => _receiveAction());
    }
  }

  bool _locked = true;
  String? _deferredAction;
  bool _firstOpen = true;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final wasLocked = _locked;
    _locked = AppLockScope.of(context);
    if (widget.bridge != null && wasLocked && !_locked) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _receiveAction();
      });
    }
  }

  static const actions = MethodChannel('connective/actions');
  Future<void> _receiveAction() async {
    if (_locked) return;
    String? action;
    try {
      action = _deferredAction ?? await actions.invokeMethod<String>('take');
      _deferredAction = null;
    } on MissingPluginException {
      return;
    }
    if (!mounted) return;
    if (_locked) {
      _deferredAction = action;
      return;
    }
    final launch = _firstOpen;
    _firstOpen = false;
    if (action == null) {
      if (launch) await store.connectOnLaunch();
      return;
    }
    Navigator.of(context).popUntil((r) => r.isFirst);
    if (action == 'widget' && !_toggling && !_isConnected) {
      final id = store.insights.value('widgetServer');
      if (id.isEmpty) {
        _onRobotToggle();
      } else if (store.servers.any((s) => s.id == id && !s.isInfoEntry)) {
        await store.connectToServer(id);
      } else {
        _showToast(tr(context, 'Choose a widget server in Settings',
            'سرور ابزارک را در تنظیمات انتخاب کنید'));
      }
      return;
    }
    if (action.startsWith('share:')) {
      await _openImport(
          tr(context, 'Import shared configuration',
              'وارد کردن پیکربندی اشتراکی'),
          tr(context, 'Subscription URL or server link',
              'نشانی اشتراک یا پیوند سرور'),
          action.substring(6));
    }
    if (action == 'connect' && !_isConnected && !_toggling) {
      _onRobotToggle();
    }
    if (action == 'servers') {
      final panel = _serverScroll.hasClients
          ? _serverScroll.position.context.storageContext
          : null;
      if (panel != null && panel.mounted) await Scrollable.ensureVisible(panel);
    }
  }

  String? _lastToastError;
  DateTime? _lastToggleTap;

  void _onStore() {
    if (!mounted) return;
    // Surface store failures (e.g. a refused/failed connect) as a
    // toast: previously lastError was only written to the log
    // pipeline, so a dial tap that failed looked exactly like a
    // tap that did nothing ("fake puppet UI" report 2026-12-12).
    final err = store.lastError;
    if (err != null && err.isNotEmpty && err != _lastToastError) {
      _lastToastError = err;
      _showToast(store.private
          ? tr(context, 'Operation failed. Check connection health.',
              'خطا در عملیات. سلامت اتصال را بررسی کنید.')
          : err);
      return;
    }
    if (err == null) _lastToastError = null;
    setState(() {});
  }

  Future<void> _loadVersion() async {
    try {
      final info = await widget.bridge?.debugInfo();
      final v = info?['versionName']?.toString();
      if (mounted && v != null && v.isNotEmpty) {
        setState(() => _versionLabel = 'v$v');
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    store.removeListener(_onStore);
    _toastTimer?.cancel();
    _pointer.dispose();
    if (widget.bridge != null) actions.setMethodCallHandler(null);
    _serverScroll.dispose();
    _search.dispose();
    _importController.dispose();
    super.dispose();
  }

  void _showToast(String msg) {
    // Callers reach here after long awaits (import/scan/test):
    // the screen may already be disposed.
    if (!mounted) return;
    _toastTimer?.cancel();
    setState(() {
      _toast = store.private && msg == store.lastError
          ? tr(context, 'Operation failed. Check connection health.',
              'خطا در عملیات. سلامت اتصال را بررسی کنید.')
          : localized(context, msg);
      _toastSeq++;
    });
    _toastTimer = Timer(const Duration(milliseconds: 4000), () {
      if (mounted) setState(() => _toast = null);
    });
  }

  void _onRobotToggle() {
    if (store.insights.flag('haptics')) HapticFeedback.mediumImpact();
    final now = DateTime.now();
    if (_lastToggleTap != null &&
        now.difference(_lastToggleTap!) < const Duration(milliseconds: 600)) {
      return;
    }
    _lastToggleTap = now;
    if (store.connectionState == ConnectionStates.disconnecting) return;
    if (_toggling) {
      // Tap during an in-flight connect = cancel (store issues a
      // disconnect; the daemon aborts the connect context). A bare
      // "Working…" toast left the user with no way to stop it.
      _showToast('Cancelling…');
      store.toggleConnection();
      return;
    }
    _lastToastError = null;
    store.toggleConnection();
  }

  void _closeMenu() => setState(() {
        _settingsOpen = false;
        _addOpen = false;
      });

  void _dismissToast() {
    _toastTimer?.cancel();
    if (_toast == store.lastError) store.dismissError();
    setState(() => _toast = null);
  }

  /// The global import menu and share intents accept either a subscription
  /// URL or one or more standalone server links.
  Future<void> _importText(String raw) async {
    if (!mounted) return;
    final text = raw.trim();
    if (text.isEmpty) {
      _showToast('Nothing to import');
      return;
    }
    final uri = text.contains(RegExp(r'\s')) ? null : Uri.tryParse(text);
    // Plain http(s) URLs are subscription endpoints; share links
    // (vless://, vmess://, ...) carry their own schemes.
    if (uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty) {
      final err = await store.tryAddSubscription(uri.host, text);
      if (!mounted) return;
      if (err == null) _showSource(false);
      _showToast(err ?? 'Config imported');
      return;
    }
    if (await importManualText(context, store, text) && mounted) {
      _showSource(true);
    }
  }

  Future<void> _openImport(String title, String placeholder,
      [String text = '']) async {
    _importController.text = text;
    await showStitchBottomDialog<void>(
      context: context,
      builder: (dialogContext) => _ImportDialog(
        title: localized(context, title),
        controller: _importController,
        placeholder: localized(context, placeholder),
        onClose: () => Navigator.of(dialogContext).pop(),
        onConfirm: () async {
          final text = _importController.text;
          Navigator.of(dialogContext).pop();
          await _importText(text);
        },
      ),
    );
  }

  Future<void> _onAddAction(String action) async {
    setState(() => _addOpen = false);
    if (action == 'url') {
      await _openImport(
        'Add subscription URL',
        'Paste subscription URL or vless:// link',
      );
    } else if (action == 'manual') {
      if (await showImportDialog(context, store) && mounted) _showSource(true);
    } else if (action == 'clipboard') {
      try {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        await _importText(data?.text ?? '');
      } on PlatformException {
        if (mounted) {
          _showToast(tr(context, 'Could not read the clipboard',
              'خواندن کلیپ‌بورد ناموفق بود'));
        }
      }
    } else if (action == 'qr') {
      final code = await Navigator.of(context).push<String>(
        MaterialPageRoute(builder: (_) => const _QrScannerPage()),
      );
      if (code == null || code.isEmpty) return;
      await _importText(code);
    } else if (action == 'json') {
      final target = store.activeServerId.isNotEmpty
          ? store.activeServerId
          : (store.selectedServerId.isNotEmpty
              ? store.selectedServerId
              : _headline?.id ?? '');
      if (target.isEmpty) {
        _showToast('No server to copy yet');
        return;
      }
      final link = await store.exportServer(target);
      if (link == null || link.isEmpty) {
        _showToast('Could not export that server');
        return;
      }
      await copySensitive(link);
      _showToast('Config JSON copied');
    }
  }

  void _selectServer(_Server s) {
    store.connectToServer(s.id);
  }

  Future<void> _syncSubscriptions() async {
    await store.updateSubscriptions();
    _showToast(store.lastError ?? 'Subscriptions updated');
  }

  Widget _serverActions(_Server row) {
    final labels = context.l10n;
    final items = {
      'favorite': row.favorite
          ? tr(context, 'Remove favorite', 'حذف از علاقه‌مندی‌ها')
          : tr(context, 'Add favorite', 'افزودن به علاقه‌مندی‌ها'),
      'select': tr(context, 'Select without connecting', 'انتخاب بدون اتصال'),
      'delay': labels.realDelay,
      'download': labels.downloadSpeed,
      'edit': tr(context, 'Edit server', 'ویرایش سرور'),
      'duplicate': tr(context, 'Duplicate', 'تکثیر'),
      'copy': tr(context, 'Copy link', 'کپی پیوند'),
      'remove': tr(context, 'Delete', 'حذف'),
    };
    return PopupMenuButton<String>(
        tooltip: tr(context, 'Server actions', 'عملیات سرور'),
        padding: EdgeInsets.zero,
        icon: Icon(Icons.more_vert,
            size: 18, color: Theme.of(context).colorScheme.primary),
        itemBuilder: (_) => [
              for (final e in items.entries)
                PopupMenuItem(
                    value: e.key,
                    child: e.key == 'download'
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                                Text(e.value),
                                Text(downloadLimit(context, store.downloadMB),
                                    style:
                                        Theme.of(context).textTheme.bodySmall)
                              ])
                        : Text(e.value))
            ],
        onSelected: (action) async {
          final server = store.servers.where((s) => s.id == row.id).firstOrNull;
          if (server == null) return;
          switch (action) {
            case 'favorite':
              await store.toggleFavorite(row.id);
            case 'select':
              await store.selectServer(row.id);
            case 'delay':
              await store.testServers([row.id]);
            case 'download':
              await store.testDownload([row.id]);
            case 'edit':
              await showServerEditor(context, store, server);
            case 'duplicate':
              await store.duplicateServer(row.id);
            case 'copy':
              final link = await store.exportServer(row.id);
              if (link != null && link.isNotEmpty) {
                await copySensitive(link);
                if (mounted) {
                  _showToast(tr(context, 'Link copied for 60 seconds',
                      'پیوند برای ۶۰ ثانیه کپی شد'));
                }
              }
            case 'remove':
              await removeWithUndo(context, store, row.id);
          }
        });
  }

  Widget _testMenu(_ServerGroup group) {
    final ids = group.ids;
    final sub = group.subscription;
    return ServerTestMenu(
      downloadMB: store.downloadMB,
      key: ValueKey(sub == null ? 'manual-test-all' : 'sub-test-${sub.id}'),
      color: Theme.of(context).colorScheme.primary,
      count: ids.length,
      onDelay: () => store.testServers(ids),
      onDownload: () => store.testDownload(ids),
      onStop: ids.any(store.testingServers.contains) ? store.cancelTests : null,
    );
  }

  bool get _filtering => _searchQuery.isNotEmpty || store.serverFilter != 'all';

  List<_ServerGroup> _serverGroups() {
    final groups = {
      for (final sub in store.orderedSubscriptions) sub.id: _ServerGroup(sub)
    };
    final manual = _ServerGroup(null);
    _ServerGroup groupOf(Server s) => groups[s.subscriptionId] ?? manual;
    final manualTab = store.manualTab;
    final servers = store.servers
        .where((s) =>
            !s.isInfoEntry && groups.containsKey(s.subscriptionId) != manualTab)
        .toList();
    for (final server in servers) {
      groupOf(server).ids.add(server.id);
    }
    for (final server in store.applyServerView(servers, query: _searchQuery)) {
      groupOf(server).visible.add(server);
    }
    return manualTab ? [manual] : groups.values.toList();
  }

  void _showSource(bool manual) {
    _search.clear();
    _resetMatches();
    store.showManualTab(manual);
  }

  void _resetMatches() {
    _collapsedMatches.clear();
    if (_serverScroll.hasClients) _serverScroll.jumpTo(0);
  }

  String _relative(DateTime? at) {
    if (at == null) return tr(context, 'never', 'هرگز');
    final d = DateTime.now().difference(at);
    if (d.inMinutes < 1) return tr(context, 'just now', 'همین حالا');
    if (d.inHours < 1) {
      return tr(context, '${d.inMinutes}m ago', '${d.inMinutes} دقیقه پیش');
    }
    if (d.inDays < 1) {
      return tr(context, '${d.inHours}h ago', '${d.inHours} ساعت پیش');
    }
    return tr(context, '${d.inDays}d ago', '${d.inDays} روز پیش');
  }

  bool _isActiveRow(_Server s) => _isConnected && s.id == store.activeServerId;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final hintText = _toggling ||
            store.connectionState == ConnectionStates.unknown
        ? _pendingStatus
        : _isConnected
            ? '${l10n.statusConnected} · ${tr(context, 'tap dial to disconnect', 'برای قطع اتصال ضربه بزنید')}'
            : '${l10n.statusDisconnected} · ${tr(context, 'tap dial to connect', 'برای اتصال ضربه بزنید')}';
    final hintColor = _toggling
        ? (_isConnected ? AppColors.tertiary : AppColors.onSurfaceVariant)
        : _isConnected
            ? AppColors.tertiary
            : AppColors.onSurfaceVariant;

    return StitchScaffold(
      topGlowAlpha: 0.12,
      bottomGlow: true,
      child: Stack(
        children: [
          Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (e) => _pointer.value = e.position,
            onPointerMove: (e) => _pointer.value = e.position,
            onPointerUp: (e) {
              if (e.kind != PointerDeviceKind.mouse) _pointer.value = null;
            },
            onPointerCancel: (_) => _pointer.value = null,
            child: MouseRegion(
              onHover: (e) => _pointer.value = e.position,
              onExit: (_) => _pointer.value = null,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final minH = math.max(constraints.maxHeight, 884.0);
                  return SingleChildScrollView(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: minH),
                      child: SizedBox(
                        width: constraints.maxWidth,
                        child: Stack(
                          children: [
                            Column(
                              children: [
                                _buildHeader(),
                                _buildMain(hintText, hintColor),
                              ],
                            ),
                            // Popovers overlay the dial (z-40 in the
                            // markup). Anchored under the header buttons:
                            // left/right gutter-lg, top = 16+40+8.
                            if (_settingsOpen || _addOpen)
                              Positioned.fill(
                                child: PopScope(
                                  canPop: false,
                                  onPopInvokedWithResult: (popped, _) {
                                    if (!popped) _closeMenu();
                                  },
                                  child: ModalBarrier(
                                    onDismiss: _closeMenu,
                                    semanticsLabel:
                                        MaterialLocalizations.of(context)
                                            .modalBarrierDismissLabel,
                                  ),
                                ),
                              ),
                            if (_settingsOpen)
                              Positioned(
                                left: AppSpacing.lg,
                                top: 64,
                                child: _settingsPopover(),
                              ),
                            if (_addOpen)
                              Positioned(
                                right: AppSpacing.lg,
                                top: 64,
                                child: _addPopover(),
                              ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          if (_toast != null)
            Positioned(
              bottom: 24,
              left: 0,
              right: 0,
              child: Center(
                // Tap to dismiss (was IgnorePointer: toasts blocked
                // nothing but also couldn't be dismissed, and at 2s
                // were gone before reading).
                child: GestureDetector(
                  onTap: _dismissToast,
                  child: _PopIn(
                    key: ValueKey(_toastSeq),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.md,
                        vertical: AppSpacing.xs,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceContainerHigh.withValues(
                          alpha: 0.95,
                        ),
                        borderRadius: AppRadius.fullAll,
                        border: Border.all(
                          color: AppColors.primary.withValues(alpha: 0.4),
                        ),
                      ),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Flexible(
                            child: Text(_toast!,
                                style: AppText.monoSm(AppColors.onSurface))),
                        CloseButton(
                            color: AppColors.onSurface,
                            onPressed: _dismissToast),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.lg,
        AppSpacing.lg,
        AppSpacing.sm,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Semantics(
            button: true,
            label: tr(context, 'Settings menu', 'منوی تنظیمات'),
            child: Pressable(
              scale: 0.95,
              onTap: () => setState(() {
                _addOpen = false;
                _settingsOpen = !_settingsOpen;
              }),
              child: (context, hovered, pressed) => AnimatedContainer(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : AppMotion.stateChange,
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.surfaceContainerLow,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: hovered
                        ? AppColors.primary.withValues(alpha: 0.6)
                        : AppColors.onSurface.withValues(alpha: 0.1),
                  ),
                ),
                child: Center(
                  child: Transform.rotate(
                    angle: _settingsOpen ? math.pi / 4 : 0,
                    child: const Icon(
                      Icons.settings,
                      size: 18,
                      color: AppColors.onSurface,
                    ),
                  ),
                ),
              ),
            ),
          ),
          AnimatedContainer(
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : AppMotion.stateChange,
            curve: AppMotion.stateChangeCurve,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: 4,
            ),
            decoration: BoxDecoration(
              color: _isConnected
                  ? AppColors.tertiaryContainer.withValues(alpha: 0.2)
                  : AppColors.surfaceContainer,
              borderRadius: AppRadius.fullAll,
              border: Border.all(
                color: _isConnected
                    ? AppColors.tertiary.withValues(alpha: 0.35)
                    : AppColors.outlineVariant,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color:
                        _isConnected ? AppColors.tertiary : AppColors.outline,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                Text(
                  _toggling || store.connectionState == ConnectionStates.unknown
                      ? _pendingStatus
                      : _isConnected
                          ? '${context.l10n.protectedBadge} · $_activeMs'
                          : context.l10n.statusDisconnected,
                  style: AppText.monoSm(
                    _isConnected
                        ? AppColors.tertiary
                        : AppColors.onSurfaceVariant,
                  ).copyWith(fontFeatures: AppText.tabularNums),
                ),
              ],
            ),
          ),
          Semantics(
            button: true,
            label: tr(context, 'Add subscription or import',
                'افزودن اشتراک یا وارد کردن'),
            child: Pressable(
              scale: 0.95,
              onTap: () => setState(() {
                _settingsOpen = false;
                _addOpen = !_addOpen;
              }),
              child: (context, hovered, pressed) => AnimatedContainer(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : AppMotion.stateChange,
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.surfaceContainerLow,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: hovered
                        ? AppColors.primary.withValues(alpha: 0.6)
                        : AppColors.onSurface.withValues(alpha: 0.1),
                  ),
                ),
                child: Center(
                  child: Transform.rotate(
                    angle: _addOpen ? math.pi / 4 : 0,
                    child: const Icon(
                      Icons.add,
                      size: 18,
                      color: AppColors.onSurface,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Settings roll-down menu. Rendered in an overlay Stack above the
  /// scroll content (see `_buildScrollContent`) so it paints and hits
  /// above the dial, matching the markup's `z-40`.
  Widget _settingsPopover() {
    return _PopIn(
      child: Container(
        width: 224,
        decoration: _popoverDecoration(),
        clipBehavior: Clip.hardEdge,
        child: Column(
          children: [
            _popoverLink(
              icon: Icons.tune,
              iconColor: Theme.of(context).colorScheme.primary,
              label: tr(context, 'Routing & Settings', 'مسیریابی و تنظیمات'),
              onTap: () {
                setState(() => _settingsOpen = false);
                Navigator.of(context).pushNamed('/settings');
              },
            ),
            const CardDivider(),
            _popoverLink(
              icon: Icons.palette_outlined,
              iconColor: Theme.of(context).colorScheme.primary,
              label: localized(context, 'Customize'),
              onTap: () {
                setState(() => _settingsOpen = false);
                editAppearance(context, store.insights, mobile: true);
              },
            ),
            const CardDivider(),
            _popoverLink(
              icon: Icons.insights,
              iconColor: Theme.of(context).colorScheme.primary,
              label: tr(context, 'Tools & insights', 'ابزارها و آمار'),
              onTap: () {
                setState(() => _settingsOpen = false);
                openTools(context, store);
              },
            ),
            const CardDivider(),
            _popoverLink(
              icon: Icons.system_update,
              iconColor: AppColors.tertiary,
              label: tr(context, 'Updates', 'به‌روزرسانی‌ها'),
              trailing: Text(
                _versionLabel,
                style: AppText.monoSm(AppColors.onSurfaceVariant),
              ),
              onTap: () {
                setState(() => _settingsOpen = false);
                Navigator.of(context).pushNamed('/updates');
              },
            ),
          ],
        ),
      ),
    );
  }

  /// + Add / Import popover (see `_settingsPopover`).
  Widget _addPopover() {
    return _PopIn(
      child: Container(
        width: 224,
        decoration: _popoverDecoration(),
        clipBehavior: Clip.hardEdge,
        child: Column(
          children: [
            _popoverItem(
              Icons.link,
              Theme.of(context).colorScheme.primary,
              tr(context, 'Subscription URL', 'نشانی اشتراک'),
              () => _onAddAction('url'),
            ),
            const CardDivider(),
            _popoverItem(
              Icons.content_paste,
              AppColors.secondary,
              tr(context, 'Add from clipboard', 'افزودن از کلیپ‌بورد'),
              () => _onAddAction('clipboard'),
            ),
            const CardDivider(),
            _popoverItem(
              Icons.qr_code_scanner,
              AppColors.tertiary,
              tr(context, 'Scan QR code', 'اسکن کد QR'),
              () => _onAddAction('qr'),
            ),
            const CardDivider(),
            _popoverItem(
              Icons.edit_note,
              AppColors.onSurfaceVariant,
              tr(context, 'Write/paste manually', 'نوشتن یا چسباندن دستی'),
              () => _onAddAction('manual'),
            ),
            const CardDivider(),
            _popoverItem(
              Icons.data_object,
              AppColors.onSurfaceVariant,
              tr(context, 'Copy JSON', 'کپی پیکربندی'),
              () => _onAddAction('json'),
            ),
          ],
        ),
      ),
    );
  }

  BoxDecoration _popoverDecoration() {
    return BoxDecoration(
      color: AppColors.surfaceContainer.withValues(alpha: 0.95),
      borderRadius: AppRadius.mdAll,
      border: Border.all(color: AppColors.onSurface.withValues(alpha: 0.15)),
    );
  }

  Widget _popoverItem(
    IconData icon,
    Color iconColor,
    String label,
    VoidCallback onTap,
  ) {
    return _popoverLink(
      icon: icon,
      iconColor: iconColor,
      label: label,
      onTap: onTap,
    );
  }

  Widget _popoverLink({
    required IconData icon,
    required Color iconColor,
    required String label,
    required VoidCallback onTap,
    Widget? trailing,
  }) {
    return Pressable(
      onTap: onTap,
      scale: 1,
      child: (context, hovered, pressed) => AnimatedContainer(
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : AppMotion.stateChange,
        color: hovered ? AppColors.surfaceContainerHigh : Colors.transparent,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        child: Row(
          children: [
            Icon(icon, size: 15, color: iconColor),
            const SizedBox(width: AppSpacing.sm),
            if (trailing == null)
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppText.bodyMd(AppColors.onSurface),
                ),
              )
            else
              Text(label, style: AppText.bodyMd(AppColors.onSurface)),
            if (trailing != null) ...[const Spacer(), trailing],
          ],
        ),
      ),
    );
  }

  Widget _buildMain(String hintText, Color hintColor) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        0,
        AppSpacing.lg,
        AppSpacing.lg,
      ),
      child: Column(
        children: [
          _buildUpdateBanner(),
          Semantics(
            container: true,
            label: tr(context, 'Connection control', 'کنترل اتصال'),
            child: _buildHero(hintText, hintColor),
          ),
          const SizedBox(height: AppSpacing.md),
          Semantics(
            container: true,
            label:
                tr(context, 'Subscriptions and servers', 'اشتراک‌ها و سرورها'),
            child: EntranceSection(
                delay: const Duration(milliseconds: 60), child: _buildPanel()),
          ),
        ],
      ),
    );
  }

  /// Visible update banner: when the (auto-)check found a newer
  /// release the user must see it HERE with a direct Install
  /// action, not only after hunt­ing through the Updates screen.
  Widget _buildUpdateBanner() {
    final svc = widget.updateService;
    if (svc == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) {
        final rel = svc.available;
        if (rel == null || rel.version == _dismissedUpdate) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.only(
            left: AppSpacing.lg,
            right: AppSpacing.lg,
            bottom: AppSpacing.sm,
          ),
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            decoration: BoxDecoration(
              color: AppColors.primaryContainer.withValues(alpha: 0.2),
              borderRadius: AppRadius.mdAll,
              border: Border.all(
                color: AppColors.primary.withValues(alpha: 0.4),
              ),
            ),
            child: Row(
              children: [
                const Icon(Icons.system_update,
                    size: 18, color: AppColors.primary),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    'Update available · v${rel.version}',
                    style: AppText.bodyMd(AppColors.onSurface),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Semantics(
                  button: true,
                  label: 'Install update ${rel.version}',
                  child: TextButton(
                    onPressed: svc.downloading ? null : () => svc.install(),
                    child: Text(svc.downloading ? 'Installing…' : 'Install'),
                  ),
                ),
                CloseButton(
                  key: const Key('dismiss-android-update'),
                  color: AppColors.onSurfaceVariant,
                  onPressed: () =>
                      setState(() => _dismissedUpdate = rel.version),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildHero(String hintText, Color hintColor) {
    final accent = Theme.of(context).colorScheme.primary;
    final custom = store.insights.value('accent').isNotEmpty;
    final pulseVisible = _isConnected || _toggling;
    final pulseColor = _toggling
        ? AppColors.secondary.withValues(alpha: 0.5)
        : AppColors.tertiary.withValues(alpha: 0.45);
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.sm),
      child: Column(
        children: [
          Pressable(
            scale: 0.97,
            onTap: _onRobotToggle,
            child: (context, hovered, pressed) => SizedBox(
              width: 176,
              height: 176,
              child: Stack(
                alignment: Alignment.center,
                clipBehavior: Clip.none,
                children: [
                  if (pulseVisible && !MediaQuery.disableAnimationsOf(context))
                    _PulseRing(color: pulseColor),
                  AnimatedContainer(
                    duration: MediaQuery.disableAnimationsOf(context)
                        ? Duration.zero
                        : AppMotion.stateChange,
                    curve: AppMotion.stateChangeCurve,
                    width: 176,
                    height: 176,
                    decoration: BoxDecoration(
                      color: custom
                          ? Color.alphaBlend(
                              accent.withValues(alpha: .12), AppColors.surface)
                          : const Color(0xFF202F45),
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: hovered || pressed || custom
                              ? accent
                              : AppColors.outlineVariant),
                    ),
                    alignment: Alignment.center,
                    child: store.insights.dial != 'robot'
                        ? Icon(dialIcon(store.insights.dial),
                            size: 64, color: accent)
                        : VpnRobot(
                            state: _robotState,
                            failed: store.lastError != null,
                            pointer: _pointer,
                            hovered: hovered,
                            pressed: pressed),
                  ),
                  Positioned.fill(
                    child:
                        DialFeedback(busy: _toggling, connected: _isConnected),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Flag(kind: _activeFlag, width: 20, height: 14),
              const SizedBox(width: AppSpacing.sm),
              Flexible(
                child: Text(
                  _activeNode,
                  style: AppText.displayLgMobile(AppColors.onSurface),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(hintText, style: AppText.bodySm(hintColor)),
          if (!store.insights.flag('hideTraffic')) ...[
            const SizedBox(height: AppSpacing.md),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              decoration: BoxDecoration(
                color: AppColors.surfaceContainerLow.withValues(alpha: 0.75),
                borderRadius: AppRadius.mdAll,
                border: Border.all(
                  color: AppColors.onSurface.withValues(alpha: 0.1),
                ),
              ),
              child: Row(
                children: [
                  _telemetryCell(_down, AppColors.secondary, 'Down'),
                  _verticalDivider(),
                  _telemetryCell(_up, AppColors.tertiary, 'Up'),
                  _verticalDivider(),
                  _telemetryCell(_time, AppColors.onSurface, 'Time'),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _verticalDivider() {
    return Container(
      width: 1,
      height: 36,
      color: AppColors.onSurface.withValues(alpha: 0.1),
    );
  }

  Widget _telemetryCell(String value, Color color, String label) {
    return Expanded(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        child: Column(
          children: [
            FittedBox(
              fit: BoxFit.scaleDown,
              child: FlipStat(value,
                  style: AppText.monoMd(color)
                      .copyWith(fontFeatures: AppText.tabularNums)),
            ),
            Text(localized(context, label),
                style: AppText.labelSm(AppColors.onSurfaceVariant)),
          ],
        ),
      ),
    );
  }

  Widget _buildPanel() {
    final groups = _serverGroups();
    final manual = store.manualTab ? groups.single : null;
    final noMatches = groups.every((g) => g.visible.isEmpty);
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surfaceContainerLow.withValues(alpha: 0.8),
        borderRadius: AppRadius.lgAll,
        border: Border.all(color: AppColors.onSurface.withValues(alpha: 0.1)),
      ),
      clipBehavior: Clip.hardEdge,
      child: Column(
        children: [
          _panelTools(manual),
          ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * 0.6),
            child: Scrollbar(
              controller: _serverScroll,
              child: CustomScrollView(
                controller: _serverScroll,
                shrinkWrap: true,
                slivers: [
                  if (groups.isEmpty ||
                      (noMatches && (_filtering || manual != null)))
                    SliverToBoxAdapter(child: _emptyServers()),
                  if (manual != null)
                    _serverSliver(manual)
                  else
                    for (final group in groups)
                      if (!_filtering ||
                          group.visible.isNotEmpty ||
                          group.ids.any(store.testingServers.contains))
                        ..._groupSlivers(group, groups.length == 1),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _panelTools(_ServerGroup? manual) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(children: [
        ServerSourceTabs(manual: manual != null, onChanged: _showSource),
        const SizedBox(height: AppSpacing.xs),
        if (manual != null)
          Row(children: [
            Expanded(
                child: Text(
                    '${_filtering ? '${manual.visible.length}/' : ''}${manual.ids.length} ${tr(context, 'servers', 'سرور')}',
                    style: AppText.titleMd(AppColors.onSurface))),
            _testMenu(manual),
            ManualServerButton(store: store, onAdded: () => _showSource(true)),
          ]),
        Row(children: [
          Expanded(
              child: StitchSearchField(
            controller: _search,
            hint: tr(context, 'Search servers', 'جستجوی سرور'),
            onChanged: (_) => setState(_resetMatches),
          )),
          ServerOrder(store, compact: true, onSort: _resetMatches),
          PopupMenuButton<String>(
            tooltip: tr(context, 'Filter', 'فیلتر'),
            icon: Icon(Icons.filter_list,
                color: store.serverFilter == 'all'
                    ? AppColors.onSurfaceVariant
                    : Theme.of(context).colorScheme.primary),
            onSelected: (value) {
              _resetMatches();
              store.setServerFilter(value);
            },
            itemBuilder: (_) => [
              for (final f in [
                'all',
                'healthy',
                'favorites',
                'fastest',
                'recent'
              ])
                CheckedPopupMenuItem(
                    value: f,
                    checked: store.serverFilter == f,
                    child: Text(localized(context, f)))
            ],
          ),
          if (manual == null && store.subscriptions.isNotEmpty)
            _smallCircleButton(
              spinning: store.updatingSubs.isNotEmpty,
              semanticLabel: tr(context, 'Update all subscriptions',
                  'به‌روزرسانی همه اشتراک‌ها'),
              icon: Icons.sync,
              iconColor: AppColors.onSurfaceVariant,
              onTap: _syncSubscriptions,
            ),
        ]),
      ]),
    );
  }

  Widget _emptyServers() => Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Text(
          _searchQuery.isNotEmpty
              ? tr(context, 'No search results', 'بدون نتیجه')
              : store.serverFilter != 'all'
                  ? tr(
                      context,
                      'No matches · Change filter or run a delay test',
                      'فیلتر را تغییر دهید یا تأخیر را بسنجید')
                  : store.manualTab
                      ? manualServersHint(context)
                      : tr(
                          context,
                          'No servers yet — add a subscription to get started',
                          'برای شروع اشتراک اضافه کنید'),
          style: AppText.monoSm(AppColors.onSurfaceVariant),
        ),
      );

  List<Widget> _groupSlivers(_ServerGroup group, bool onlyGroup) {
    final id = group.subscription!.id;
    // Search opens matching groups without changing the user's normal view.
    final expanded = _filtering
        ? !_collapsedMatches.contains(id)
        : store.expandedGroup(id) ?? onlyGroup;
    void toggle() => setState(() {
          if (!_filtering) {
            store.expandGroups({id: !expanded});
          } else if (expanded) {
            _collapsedMatches.add(id);
          } else {
            _collapsedMatches.remove(id);
          }
        });

    return [
      SliverToBoxAdapter(
        key: ValueKey('sub-header-$id'),
        child: _groupHeader(group, expanded, toggle),
      ),
      if (expanded && group.visible.isNotEmpty) _serverSliver(group),
    ];
  }

  Widget _serverSliver(_ServerGroup group) => SliverList.builder(
        itemCount: group.visible.length,
        itemBuilder: (_, index) {
          final row = _row(group.visible[index]);
          return Column(key: ValueKey(row.id), children: [
            const CardDivider(),
            _serverRow(row, _isActiveRow(row)),
          ]);
        },
      );

  Widget _groupHeader(_ServerGroup group, bool expanded, VoidCallback toggle) {
    final sub = group.subscription!;
    final name = store.private ? '••••' : sub.name;
    final count = group.ids.length;
    final meta = [
      if (count == 0)
        tr(context, 'No servers yet', 'هنوز سروری نیست')
      else if (_filtering)
        '${group.visible.length}/$count ${tr(context, 'servers', 'سرور')}'
      else
        '$count ${tr(context, 'servers', 'سرور')}',
      if (!store.private && sub.lastUpdate != null) _relative(sub.lastUpdate),
    ].join(' · ');
    final usage = store.private ? '' : sub.traffic.summary();
    return ColoredBox(
      color: AppColors.surfaceContainer,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const CardDivider(),
        Row(children: [
          Expanded(
              child: Semantics(
            button: true,
            expanded: expanded,
            child: Pressable(
              key: ValueKey('sub-toggle-${sub.id}'),
              onTap: toggle,
              child: (context, hovered, pressed) => Padding(
                padding: const EdgeInsetsDirectional.only(
                    start: AppSpacing.md,
                    top: AppSpacing.md,
                    bottom: AppSpacing.md),
                child: Row(children: [
                  Expanded(
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        Text(name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.titleMd(AppColors.onSurface)),
                        Text(meta,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppText.monoSm(AppColors.onSurfaceVariant)),
                      ])),
                  SizedBox(
                      width: 44,
                      child: AnimatedRotation(
                        turns: expanded ? 0.5 : 0,
                        duration: MediaQuery.disableAnimationsOf(context)
                            ? Duration.zero
                            : AppMotion.stateChange,
                        child: const Icon(Icons.expand_more,
                            color: AppColors.onSurfaceVariant),
                      )),
                ]),
              ),
            ),
          )),
          _testMenu(group),
          _subscriptionActions(sub),
        ]),
        if (expanded && usage.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(
                AppSpacing.md, 0, AppSpacing.md, AppSpacing.sm),
            child: Text(
                tr(context, usage, usage.replaceFirst('Expires', 'انقضا')),
                style: AppText.monoSm(AppColors.onSurfaceVariant)),
          ),
        if (expanded && !store.private && sub.traffic.hasLimit)
          LinearProgressIndicator(
              value: sub.traffic.usedFraction, minHeight: 3),
      ]),
    );
  }

  Widget _subscriptionActions(Subscription subscription) => PopupMenuButton<
          String>(
      tooltip: tr(context, 'Subscription actions', 'عملیات اشتراک'),
      icon: const Icon(Icons.more_horiz),
      onSelected: (v) => v == 'refresh'
          ? store.updateSubscriptions(subscription.id)
          : subscriptionMenu(context, store, subscription, v),
      itemBuilder: (_) => [
            PopupMenuItem(
                value: 'refresh', child: Text(localized(context, 'Refresh'))),
            PopupMenuItem(
                value: 'edit',
                child: Text(tr(context, 'Edit subscription', 'ویرایش اشتراک'))),
            PopupMenuItem(
                value: 'delete', child: Text(localized(context, 'Delete'))),
          ]);

  Widget _smallCircleButton({
    required IconData icon,
    required Color iconColor,
    required VoidCallback onTap,
    bool spinning = false,
    String? semanticLabel,
  }) {
    return Semantics(
      button: true,
      label: semanticLabel,
      child: Pressable(
        scale: 0.95,
        onTap: onTap,
        child: (context, hovered, pressed) => AnimatedContainer(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : AppMotion.stateChange,
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: AppColors.surfaceContainerHigh.withValues(alpha: 0.8),
            shape: BoxShape.circle,
            border: Border.all(
              color: hovered
                  ? AppColors.primary.withValues(alpha: 0.6)
                  : AppColors.onSurface.withValues(alpha: 0.1),
            ),
          ),
          child: Center(
            child: spinning
                ? _SpinIcon(icon: icon, color: iconColor, size: 15)
                : Icon(icon, size: 15, color: iconColor),
          ),
        ),
      ),
    );
  }

  Widget _serverRow(_Server s, bool isActive) {
    final scheme = Theme.of(context).colorScheme;
    final failedTest = s.status == _ServerStatus.offline;
    final selected =
        isActive || (!_isConnected && s.id == store.selectedServerId);
    const detailColor = AppColors.onSurfaceVariant;
    final content = Container(
      padding: EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: store.insights.serverPadding(AppSpacing.md)),
      decoration: BoxDecoration(
        color: selected
            ? scheme.primaryContainer.withValues(alpha: 0.15)
            : Colors.transparent,
        border: Border(
          left: BorderSide(
            width: 2,
            color: selected ? scheme.primary : Colors.transparent,
          ),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Row(
              children: [
                Flag(kind: s.flag),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              s.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppText.titleMd(AppColors.onSurface),
                            ),
                          ),
                          if (s.favorite) ...[
                            const SizedBox(width: AppSpacing.xs),
                            Icon(
                              Icons.star,
                              size: 14,
                              color: scheme.primary,
                            ),
                          ],
                        ],
                      ),
                      if (store.testingServers.contains(s.id))
                        Text(
                            store.testingDownload
                                ? tr(context, 'Downloading…', 'در حال دانلود…')
                                : tr(
                                    context, 'Testing delay…', 'آزمایش تأخیر…'),
                            style: AppText.monoSm(scheme.primary))
                      else if (s.downloadLabel.isNotEmpty)
                        Text(s.downloadLabel,
                            style: AppText.monoSm(AppColors.tertiary)),
                      Text(
                        s.detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppText.monoSm(detailColor),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          if (failedTest)
            Text(localized(context, isActive ? 'Connected' : 'Test failed'),
                style: AppText.monoSm(
                    isActive ? AppColors.tertiary : AppColors.error))
          else
            FlipStat(
              s.status == _ServerStatus.untested
                  ? tr(context, 'Untested', 'آزمایش نشده')
                  : '${s.ms} ms',
              style: AppText.monoSm(
                s.status == _ServerStatus.untested
                    ? AppColors.onSurfaceVariant
                    : s.status == _ServerStatus.degraded
                        ? AppColors.secondary
                        : AppColors.tertiary,
              ).copyWith(fontFeatures: AppText.tabularNums),
            ),
          const SizedBox(width: AppSpacing.xs),
          Icon(
            isActive ? Icons.check_circle_outlined : Icons.chevron_right,
            size: 14,
            color: isActive ? AppColors.tertiary : AppColors.onSurfaceVariant,
          ),
          _serverActions(s),
        ],
      ),
    );
    return Pressable(
      scale: 0.985,
      onTap: () => _selectServer(s),
      child: (context, hovered, pressed) => AnimatedContainer(
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : AppMotion.stateChange,
        color:
            hovered ? AppColors.surfaceContainer.withValues(alpha: 0.6) : null,
        child: content,
      ),
    );
  }
}

/// `animate-pop-in`: popIn 160ms cubic-bezier(0.2,0,0,1),
/// from opacity 0 / translateY(-6px) / scale(.96).
class _PopIn extends StatelessWidget {
  const _PopIn({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : const Duration(milliseconds: 160),
      curve: AppMotion.stateChangeCurve,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, -6 * (1 - t)),
            child: Transform.scale(scale: 0.96 + 0.04 * t, child: child),
          ),
        );
      },
      child: child,
    );
  }
}

/// `animate-pulse-ring`: pulseRing 2.4s cubic-bezier(0.2,0,0,1) infinite.
class _PulseRing extends StatefulWidget {
  const _PulseRing({required this.color});
  final Color color;

  @override
  State<_PulseRing> createState() => _PulseRingState();
}

class _PulseRingState extends State<_PulseRing>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: AppMotion.pulseRing,
    );
  }

  // Reduced motion stops the ticker entirely (bug50): hiding the
  // ring in build left the repeat() controller burning frames.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.of(context).disableAnimations) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.of(context).disableAnimations) {
      return const SizedBox.shrink();
    }
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final t = _controller.value;
        final double scale;
        final double opacity;
        if (t < 0.75) {
          final e = AppMotion.stateChangeCurve.transform(t / 0.75);
          scale = 0.94 + (1.16 - 0.94) * e;
          opacity = 0.55 * (1 - e);
        } else {
          scale = 1.16;
          opacity = 0;
        }
        return Opacity(
          opacity: opacity.clamp(0, 1),
          child: Transform.scale(scale: scale, child: child),
        );
      },
      child: Container(
        width: 176,
        height: 176,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: widget.color),
        ),
      ),
    );
  }
}

/// `animate-spin-fast` on the dashboard: spinSlow 0.8s linear infinite.
class _SpinIcon extends StatefulWidget {
  const _SpinIcon({
    required this.icon,
    required this.color,
    required this.size,
  });
  final IconData icon;
  final Color color;
  final double size;

  @override
  State<_SpinIcon> createState() => _SpinIconState();
}

class _SpinIconState extends State<_SpinIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    );
  }

  // Reduced motion stops the ticker entirely (bug50).
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.of(context).disableAnimations) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.of(context).disableAnimations) {
      return Icon(widget.icon, size: widget.size, color: widget.color);
    }
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        return Transform.rotate(
          angle: _controller.value * 2 * math.pi,
          child: child,
        );
      },
      child: Icon(widget.icon, size: widget.size, color: widget.color),
    );
  }
}

/// Add subscription / import bottom sheet, verbatim from the markup.
class _ImportDialog extends StatelessWidget {
  const _ImportDialog({
    required this.title,
    required this.placeholder,
    required this.controller,
    required this.onClose,
    required this.onConfirm,
  });

  final String title;
  final String placeholder;
  final TextEditingController controller;
  final VoidCallback onClose;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surfaceContainerLow,
        borderRadius: AppRadius.lgAll,
        border: Border.all(color: AppColors.onSurface.withValues(alpha: 0.15)),
      ),
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                  child: Text(title,
                      style: AppText.headlineMd(AppColors.onSurface))),
              CircleIconButton(
                icon: Icons.close,
                size: 32,
                iconSize: 15,
                background: AppColors.surfaceContainer,
                iconColor: AppColors.onSurfaceVariant,
                borderAlpha: 0,
                hoverBorderPrimary: false,
                onTap: onClose,
                semanticLabel: tr(context, 'Close dialog', 'بستن پنجره'),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          TextField(
            controller: controller,
            keyboardType: TextInputType.url,
            textDirection: TextDirection.ltr,
            enableSuggestions: false,
            autocorrect: false,
            enableIMEPersonalizedLearning: false,
            style: AppText.bodyMd(AppColors.onSurface),
            cursorColor: AppColors.primary,
            decoration: InputDecoration(
              hintText: placeholder,
              hintStyle: AppText.bodyMd(AppColors.onSurfaceVariant),
              isDense: true,
              filled: true,
              fillColor: AppColors.surfaceDim,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              border: OutlineInputBorder(
                borderRadius: AppRadius.smAll,
                borderSide: BorderSide(
                  color: AppColors.onSurface.withValues(alpha: 0.15),
                ),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: AppRadius.smAll,
                borderSide: BorderSide(
                  color: AppColors.onSurface.withValues(alpha: 0.15),
                ),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: AppRadius.smAll,
                borderSide: const BorderSide(color: AppColors.primary),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              Pressable(
                scale: 1,
                onTap: onClose,
                child: (context, hovered, pressed) => Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.lg,
                    vertical: AppSpacing.sm,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.surfaceContainer,
                    borderRadius: AppRadius.fullAll,
                  ),
                  child: Text(
                    localized(context, 'Cancel'),
                    style: AppText.labelLg(AppColors.onSurface),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Pressable(
                scale: 1,
                onTap: onConfirm,
                child: (context, hovered, pressed) => Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.lg,
                    vertical: AppSpacing.sm,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.primaryContainer,
                    borderRadius: AppRadius.fullAll,
                  ),
                  child: Text(
                    localized(context, 'Import'),
                    style: AppText.labelLg(AppColors.onPrimaryContainer),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Minimal QR scanner page for the Add popover (mobile_scanner):
/// pops with the first decoded value, or null on close/camera error.
class _QrScannerPage extends StatefulWidget {
  const _QrScannerPage();

  @override
  State<_QrScannerPage> createState() => _QrScannerPageState();
}

class _QrScannerPageState extends State<_QrScannerPage> {
  bool _handled = false;
  final scanner = MobileScannerController();
  @override
  void dispose() {
    scanner.dispose();
    super.dispose();
  }

  Future<void> gallery() async {
    try {
      final path = (await FilePicker.platform.pickFiles(type: FileType.image))
          ?.files
          .single
          .path;
      if (path == null || !mounted || _handled) return;
      final result = await scanner.analyzeImage(path);
      final code = result?.barcodes
          .map((b) => b.rawValue)
          .whereType<String>()
          .where((v) => v.isNotEmpty)
          .firstOrNull;
      if (!mounted || _handled) return;
      if (code != null) {
        _handled = true;
        Navigator.pop(context, code);
        return;
      }
    } catch (_) {}
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr(context, 'Could not read a QR code from this image.',
              'خواندن کد QR از تصویر ممکن نشد.'))));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(tr(context, 'Scan QR code', 'اسکن کد QR')),
        actions: [
          IconButton(
              tooltip: tr(context, 'Choose image', 'انتخاب تصویر'),
              onPressed: gallery,
              icon: const Icon(Icons.photo_library_outlined))
        ],
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
      ),
      body: MobileScanner(
        controller: scanner,
        onDetect: (capture) {
          if (_handled) return;
          final code = capture.barcodes
              .map((b) => b.rawValue)
              .whereType<String>()
              .where((v) => v.isNotEmpty)
              .firstOrNull;
          if (code == null) return;
          _handled = true;
          Navigator.of(context).pop(code);
        },
      ),
    );
  }
}
