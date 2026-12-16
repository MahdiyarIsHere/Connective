import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../l10n/l10n_ext.dart';
import '../../l10n/labels.dart';
import '../../widgets/server_order.dart' show tr;
import '../../models/connection_state.dart';
import '../../models/settings.dart';
import '../../models/stats.dart' show LogEntry;
import '../../services/android_bridge.dart';
import '../../services/android_update_service.dart';
import '../../state/app_store.dart';
import '../../widgets/app_identity.dart';
import '../../widgets/guide_label.dart';

import '../theme/app_tokens.dart';
import '../widgets/common.dart';

enum _SplitMode { off, bypass, only }

class _PickerApp {
  const _PickerApp({
    required this.identity,
    required this.packageId,
    required this.selected,
  });
  final AppIdentity identity;
  String get name => identity.name;
  final String packageId;
  final bool selected;

  _PickerApp copyWith({bool? selected}) => _PickerApp(
        identity: identity,
        packageId: packageId,
        selected: selected ?? this.selected,
      );
}

/// Settings (stitch_project_interface_redesign(8)). Live-wired: every
/// control reads/writes [AppStore] settings; the app picker loads
/// real installed apps through the bridge.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.store,
    required this.bridge,
    this.updateService,
    this.onOpenSessionLogs,
  });

  final AppStore store;
  final AndroidBridge bridge;
  final AndroidUpdateService? updateService;
  final VoidCallback? onOpenSessionLogs;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  AppStore get store => widget.store;

  String get _routing => switch (store.settings.routingMode) {
        'global' => 'Global',
        'iran-direct' => 'Iran Direct',
        _ => 'Rules',
      };
  String get _dns =>
      store.settings.dnsMode == 'system' ? 'System' : 'Proxy-aware';
  bool get _reconnectOn => store.settings.killSwitch;

  _SplitMode get _splitMode => switch (store.settings.splitMode) {
        'bypass' => _SplitMode.bypass,
        'only' => _SplitMode.only,
        _ => _SplitMode.off,
      };

  String? _splitError;
  String _logFilter = 'ALL';
  bool _logCopied = false;
  String _versionLine = 'v6.1.4 · libbox 1.14.9 · singbox 1.14.9';

  late final TextEditingController _mtuController =
      TextEditingController(text: '${store.settings.mtu}');
  Timer? _mtuDebounce;

  List<_PickerApp> _apps = const [];
  bool _appsLoaded = false;

  @override
  void initState() {
    super.initState();
    store.addListener(_onStore);
    widget.updateService?.addListener(_onStore);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) store.refreshLogs();
    });
    _loadVersionLine();
  }

  void _onStore() {
    if (mounted) setState(() {});
  }

  Future<void> _loadVersionLine() async {
    try {
      final info = await widget.bridge.debugInfo();
      final v = info['versionName']?.toString() ?? '6.1.4';
      final libbox = info['libboxVersion']?.toString() ?? '1.14.9';
      var singbox = '1.14.9';
      final eng = info['engine'];
      if (eng is Map && eng['singBox'] != null) {
        singbox = eng['singBox'].toString();
      }
      if (mounted) {
        setState(
            () => _versionLine = 'v$v · libbox $libbox · singbox $singbox');
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _mtuDebounce?.cancel();
    store.removeListener(_onStore);
    widget.updateService?.removeListener(_onStore);
    _mtuController.dispose();
    super.dispose();
  }

  List<String> get _selectedAppNames {
    final byPkg = {for (final a in _apps) a.packageId: a.name};
    return [
      for (final pkg in store.settings.splitApps) byPkg[pkg] ?? pkg,
    ];
  }

  void _onSplitMode(_SplitMode mode) {
    final value = switch (mode) {
      _SplitMode.off => 'off',
      _SplitMode.bypass => 'bypass',
      _SplitMode.only => 'only',
    };
    // Kill switch blocks non-tunnel egress, so split tunneling
    // conflicts with it (backend Conflict()). Pre-check HERE with a
    // visible error: previously the mode write was silently rejected
    // and the picker opened over a mode that stayed off.
    if (value != 'off' && store.settings.killSwitch) {
      setState(() => _splitError =
          'Kill switch is on — it blocks split-tunneled apps. Turn off "Reconnect on drop" (kill switch) first.');
      return;
    }
    if (value == 'only' && store.settings.routingMode == 'iran-direct') {
      setState(() => _splitError =
          'Split "only" mode conflicts with Iran Direct — choose bypass/off or another routing mode.');
      return;
    }
    if (_splitError != null) setState(() => _splitError = null);
    store.setSplitMode(value);
    if (mode != _SplitMode.off) {
      _openAppPicker();
    }
  }

  Future<_PickerApp> _manualApp(String pkg) async {
    Map<String, dynamic>? info;
    try {
      info = await widget.bridge.appInfo(pkg);
    } on PlatformException {
      // Keep configured rules visible even when the package isn't accessible.
    } on MissingPluginException {
      // Older platform bridges can still add and remove package IDs.
    }
    return _PickerApp(
        identity: AppIdentity.android(pkg, info),
        packageId: pkg,
        selected: true);
  }

  Future<void> _loadApps() async {
    List<Map<String, dynamic>> installed = const [];
    try {
      installed = await widget.bridge.installedApps();
    } catch (_) {}
    if (!mounted) return;
    // Canonical package ids are lowercased (backend
    // NormalizePackageName + store writes lowercase): normalize BOTH
    // sides once at load so configured.contains(pkg) and manual-add
    // dedupe cannot mismatch on case.
    final configured = {
      for (final p in store.settings.splitApps) p.trim().toLowerCase()
    };
    final seen = <String>{};
    final apps = <_PickerApp>[];
    for (final e in installed) {
      final pkg = ((e['packageName'] as String?) ?? '').trim().toLowerCase();
      if (pkg.isEmpty || !seen.add(pkg)) continue;
      apps.add(_PickerApp(
        identity: AppIdentity.android(pkg, e),
        packageId: pkg,
        selected: configured.contains(pkg),
      ));
    }
    // Configured packages the launchable-apps query did not return
    // (still removable, shown by package id like the old picker).
    apps.addAll(await Future.wait(configured.difference(seen).map(_manualApp)));
    if (!mounted) return;
    setState(() {
      _apps = apps;
      _appsLoaded = true;
    });
  }

  Future<void> _openAppPicker() async {
    if (!_appsLoaded) await _loadApps();
    if (!mounted) return;
    await showStitchBottomDialog<void>(
      context: context,
      builder: (dialogContext) => _AppPickerDialog(
        title: _splitMode == _SplitMode.bypass
            ? 'Bypass VPN for apps'
            : 'Only these apps use VPN',
        apps: _apps,
        lookup: _manualApp,
        onAddPackage: (app) {
          store.setSplitAppSelected(app.packageId, true);
          setState(() => _apps = [..._apps, app]);
        },
        onToggle: (app) {
          final sel = !app.selected;
          store.setSplitAppSelected(app.packageId, sel);
          setState(() {
            _apps = _apps
                .map((a) => a.packageId == app.packageId
                    ? a.copyWith(selected: sel)
                    : a)
                .toList();
          });
        },
        onClose: () => Navigator.of(dialogContext).pop(),
      ),
    );
    // Picker closed: a held split-only intent with still no apps
    // picked must not fire on some later unrelated add.
    store.clearPendingSplitOnly();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final selectedNames = _selectedAppNames;
    final splitVisible = _splitMode != _SplitMode.off;

    return StitchScaffold(
      topGlowAlpha: 0.08,
      child: Stack(
        children: [
          SingleChildScrollView(
            padding: const EdgeInsets.only(top: 65),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.lg,
                AppSpacing.lg,
                AppSpacing.lg,
              ),
              child: Column(
                children: [
                  EntranceSection(
                    delay: const Duration(milliseconds: 20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SectionHeading('Routing',
                            guide: SettingGuide.routing),
                        const SizedBox(height: AppSpacing.sm),
                        StitchCard(
                          child: Column(
                            children: [
                              RadioRow(
                                title: 'Global',
                                subtitle:
                                    'Route IPv4 and IPv6 through the VPN by default',
                                selected: _routing == 'Global',
                                onTap: () => store.updateSettings(store.settings
                                    .copyWith(routingMode: 'global')),
                              ),
                              const CardDivider(),
                              RadioRow(
                                title: 'Rules',
                                subtitle:
                                    'Bypass LAN/private, route the rest by rule',
                                selected: _routing == 'Rules',
                                onTap: () => store.updateSettings(store.settings
                                    .copyWith(routingMode: 'rules')),
                              ),
                              const CardDivider(),
                              RadioRow(
                                title: 'Iran Direct',
                                subtitle:
                                    'Iranian sites direct (Shecan DNS), rest via VPN',
                                selected: _routing == 'Iran Direct',
                                onTap: () {
                                  // Backend rejects kill-switch+Iran
                                  // and split-only+Iran namedly; say
                                  // so inline instead of a silent no-op.
                                  if (store.settings.killSwitch) {
                                    setState(() => _splitError =
                                        'Iran Direct conflicts with the kill switch — turn "Reconnect on drop" off first.');
                                    return;
                                  }
                                  if (store.settings.splitMode == 'only') {
                                    setState(() => _splitError =
                                        'Split "only" mode conflicts with Iran Direct — choose bypass/off or another routing mode.');
                                    return;
                                  }
                                  if (_splitError != null) {
                                    setState(() => _splitError = null);
                                  }
                                  store.updateSettings(store.settings.copyWith(
                                      routingMode: 'iran-direct',
                                      dnsMode: 'proxy-aware'));
                                },
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 70),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SectionHeading('DNS', guide: SettingGuide.dns),
                        const SizedBox(height: AppSpacing.sm),
                        StitchCard(
                          child: Column(
                            children: [
                              RadioRow(
                                title: 'Proxy-aware',
                                subtitle:
                                    'Lookups go through the tunnel (anti-leak)',
                                selected: _dns == 'Proxy-aware',
                                onTap: () => store.updateSettings(store.settings
                                    .copyWith(dnsMode: 'proxy-aware')),
                              ),
                              const CardDivider(),
                              RadioRow(
                                title: 'System',
                                subtitle: 'Use the network resolver directly',
                                selected: _dns == 'System',
                                onTap: () => store.updateSettings(
                                    store.settings.copyWith(dnsMode: 'system')),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 120),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SectionHeading('Kill switch',
                            guide: SettingGuide.reconnect),
                        const SizedBox(height: AppSpacing.sm),
                        StitchCard(
                          padding: const EdgeInsets.all(AppSpacing.md),
                          clip: false,
                          child: Column(
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          localized(
                                              context, 'Reconnect on drop'),
                                          style: AppText.titleMd(
                                            AppColors.onSurface,
                                          ),
                                        ),
                                        Text(
                                          localized(context,
                                              'Keep VPN routes active and retry the same server if the connection drops. Internet access may pause until you reconnect or disconnect.'),
                                          style: AppText.bodySm(
                                            AppColors.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.md),
                                  StitchSwitch(
                                    value: _reconnectOn,
                                    onChanged: (v) {
                                      // Reverse direction of the split
                                      // pre-check: enabling the kill
                                      // switch while split tunneling is
                                      // on is rejected by the backend —
                                      // say so here instead of silently
                                      // leaving the toggle lying.
                                      if (v &&
                                          store.settings.splitMode != 'off') {
                                        setState(() => _splitError =
                                            'Split tunneling is on — the kill switch would block split-tunneled apps. Turn split tunneling off first.');
                                        return;
                                      }
                                      if (v &&
                                          store.settings.routingMode ==
                                              'iran-direct') {
                                        setState(() => _splitError =
                                            'Iran Direct is on — the kill switch would block Iranian direct traffic. Turn Iran Direct off first.');
                                        return;
                                      }
                                      store.updateSettings(store.settings
                                          .copyWith(killSwitch: v));
                                    },
                                    semanticLabel: 'Reconnect on drop',
                                  ),
                                ],
                              ),
                              const SizedBox(height: AppSpacing.md),
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          localized(context, 'Notifications'),
                                          style: AppText.titleMd(
                                            AppColors.onSurface,
                                          ),
                                        ),
                                        Text(
                                          localized(context,
                                              'Status changes: connected, disconnected, failover'),
                                          style: AppText.bodySm(
                                            AppColors.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.md),
                                  StitchSwitch(
                                    value: store.notificationsEnabled,
                                    onChanged: (v) => store.setNotifications(v),
                                    semanticLabel: 'Notifications',
                                  ),
                                ],
                              ),
                              const SizedBox(height: AppSpacing.md),
                              Container(
                                decoration: const BoxDecoration(
                                  border: Border(
                                    top: BorderSide(color: Color(0x1AF4F4F5)),
                                  ),
                                ),
                                padding: const EdgeInsets.only(
                                  top: AppSpacing.md,
                                ),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Text(
                                      localized(context,
                                          'For full coverage, choose Global, Proxy-aware DNS and Split tunneling Off. Reconnect after changes. To block traffic if the VPN stops, enable Always-on VPN and Block connections without VPN in Android settings.'),
                                      style: AppText.bodySm(
                                        AppColors.onSurfaceVariant,
                                      ),
                                    ),
                                    const SizedBox(height: AppSpacing.sm),
                                    Pressable(
                                      onTap: () =>
                                          widget.bridge.openVpnSettings(),
                                      scale: 0.98,
                                      child: (context, hovered, pressed) =>
                                          AnimatedContainer(
                                        duration: AppMotion.stateChange,
                                        curve: AppMotion.stateChangeCurve,
                                        alignment: Alignment.center,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: AppSpacing.md,
                                          vertical: AppSpacing.sm,
                                        ),
                                        decoration: BoxDecoration(
                                          color: AppColors.surfaceContainerHigh,
                                          borderRadius: AppRadius.fullAll,
                                          border: Border.all(
                                            color: hovered
                                                ? AppColors.primary.withValues(
                                                    alpha: 0.6,
                                                  )
                                                : AppColors.onSurface
                                                    .withValues(
                                                    alpha: 0.15,
                                                  ),
                                          ),
                                        ),
                                        child: Text(
                                          localized(context,
                                              'Open Android VPN settings'),
                                          style: AppText.labelLg(
                                            AppColors.onSurface,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 170),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SectionHeading('Split tunneling',
                            guide: SettingGuide.split),
                        const SizedBox(height: AppSpacing.sm),
                        StitchCard(
                          child: Column(
                            children: [
                              RadioRow(
                                title: 'Off',
                                subtitle:
                                    'Everything follows the routing mode above',
                                selected: _splitMode == _SplitMode.off,
                                onTap: () => _onSplitMode(_SplitMode.off),
                              ),
                              const CardDivider(),
                              RadioRow(
                                title: 'Bypass VPN for these apps',
                                subtitle:
                                    'Listed apps connect directly, rest uses the VPN',
                                selected: _splitMode == _SplitMode.bypass,
                                onTap: () => _onSplitMode(_SplitMode.bypass),
                              ),
                              const CardDivider(),
                              RadioRow(
                                title: 'Only these apps use VPN',
                                subtitle:
                                    'Listed apps use the VPN, rest connects directly',
                                selected: _splitMode == _SplitMode.only,
                                onTap: () => _onSplitMode(_SplitMode.only),
                              ),
                            ],
                          ),
                        ),
                        if (_splitError != null) ...[
                          const SizedBox(height: AppSpacing.sm),
                          ErrorBanner(
                            message: _splitError!,
                            onDismiss: () => setState(() => _splitError = null),
                          ),
                        ],
                        if (splitVisible) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.md,
                              vertical: AppSpacing.sm,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.surfaceContainerLow.withValues(
                                alpha: 0.8,
                              ),
                              borderRadius: AppRadius.mdAll,
                              border: Border.all(
                                color: AppColors.primary.withValues(alpha: 0.3),
                              ),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        tr(
                                            context,
                                            '${_splitMode == _SplitMode.bypass ? 'Bypassing' : 'VPN only for'} ${selectedNames.length} ${selectedNames.length == 1 ? 'app' : 'apps'}',
                                            '${_splitMode == _SplitMode.bypass ? 'اتصال مستقیم برای' : 'VPN فقط برای'} ${selectedNames.length} برنامه'),
                                        style: AppText.labelLg(
                                          AppColors.onSurface,
                                        ),
                                      ),
                                      Text(
                                        selectedNames.isEmpty
                                            ? localized(
                                                context, 'No apps selected')
                                            : store.private
                                                ? '••••'
                                                : selectedNames.join(', '),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: AppText.monoSm(
                                          AppColors.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: AppSpacing.sm),
                                Pressable(
                                  scale: 0.95,
                                  onTap: _openAppPicker,
                                  child: (context, hovered, pressed) =>
                                      Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: AppSpacing.md,
                                      vertical: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      color: AppColors.primaryContainer,
                                      borderRadius: AppRadius.fullAll,
                                    ),
                                    child: Text(
                                      localized(context, 'Choose apps'),
                                      style: AppText.labelSm(
                                        AppColors.onPrimaryContainer,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 220),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SectionHeading('Network'),
                        const SizedBox(height: AppSpacing.sm),
                        StitchCard(
                          padding: const EdgeInsets.all(AppSpacing.md),
                          clip: false,
                          child: Column(
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        GuideLabel(
                                          'MTU',
                                          guide: SettingGuide.mtu,
                                          style: AppText.titleMd(
                                            AppColors.onSurface,
                                          ),
                                        ),
                                        Text(
                                          localized(context,
                                              '1280–9000 · default 1500'),
                                          style: AppText.monoSm(
                                            AppColors.onSurfaceVariant,
                                          ).copyWith(
                                            fontFeatures: AppText.tabularNums,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ],
                                    ),
                                  ),
                                  SizedBox(
                                    width: 96,
                                    child: TextField(
                                      controller: _mtuController,
                                      onChanged: (v) {
                                        // Debounced: no IPC write per keystroke.
                                        _mtuDebounce?.cancel();
                                        _mtuDebounce = Timer(
                                            const Duration(milliseconds: 600),
                                            () {
                                          final n = int.tryParse(v.trim());
                                          if (n != null &&
                                              n >= AppSettings.mtuMin &&
                                              n <= AppSettings.mtuMax) {
                                            store.updateSettings(store.settings
                                                .copyWith(mtu: n));
                                          }
                                        });
                                      },
                                      onEditingComplete: () {
                                        final n = int.tryParse(
                                            _mtuController.text.trim());
                                        if (n == null ||
                                            n < AppSettings.mtuMin ||
                                            n > AppSettings.mtuMax) {
                                          _mtuController.text =
                                              '${store.settings.mtu}';
                                        }
                                        FocusScope.of(context).unfocus();
                                      },
                                      keyboardType: TextInputType.number,
                                      textAlign: TextAlign.right,
                                      style: AppText.monoMd(AppColors.onSurface)
                                          .copyWith(
                                        fontFeatures: AppText.tabularNums,
                                      ),
                                      cursorColor:
                                          Theme.of(context).colorScheme.primary,
                                      inputFormatters: [
                                        FilteringTextInputFormatter.digitsOnly,
                                      ],
                                      decoration: InputDecoration(
                                        isDense: true,
                                        filled: true,
                                        fillColor: AppColors.surfaceDim,
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                          horizontal: AppSpacing.md,
                                          vertical: 6,
                                        ),
                                        border: OutlineInputBorder(
                                          borderRadius: AppRadius.smAll,
                                          borderSide: BorderSide(
                                            color: AppColors.onSurface
                                                .withValues(alpha: 0.15),
                                          ),
                                        ),
                                        enabledBorder: OutlineInputBorder(
                                          borderRadius: AppRadius.smAll,
                                          borderSide: BorderSide(
                                            color: AppColors.onSurface
                                                .withValues(alpha: 0.15),
                                          ),
                                        ),
                                        focusedBorder: OutlineInputBorder(
                                          borderRadius: AppRadius.smAll,
                                          borderSide: BorderSide(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .primary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: AppSpacing.sm),
                              Container(
                                decoration: const BoxDecoration(
                                  border: Border(
                                    top: BorderSide(color: Color(0x1AF4F4F5)),
                                  ),
                                ),
                                padding: const EdgeInsets.only(
                                  top: AppSpacing.xs,
                                ),
                                child: Wrap(
                                  alignment: WrapAlignment.spaceBetween,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  spacing: AppSpacing.xs,
                                  runSpacing: AppSpacing.xs,
                                  children: [
                                    Text(
                                      localized(context, 'Presets'),
                                      style: AppText.labelSm(
                                        AppColors.onSurfaceVariant,
                                      ),
                                    ),
                                    Wrap(
                                        spacing: AppSpacing.xs,
                                        runSpacing: AppSpacing.xs,
                                        children: [
                                          for (final preset in const [
                                            AppSettings.mtuMin,
                                            1420,
                                            AppSettings.mtuDefault,
                                            AppSettings.mtuMax,
                                          ])
                                            _mtuPresetButton(preset),
                                        ]),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 270),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.xs,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Flexible(
                                child: SectionHeading(
                                  'Diagnostics & Logs',
                                  paddingHorizontal: 0,
                                ),
                              ),
                              Flexible(
                                child: Text(
                                  tr(
                                      context,
                                      'Live · ${_filteredLogs().length} entries',
                                      'زنده · ${_filteredLogs().length} مورد'),
                                  textAlign: TextAlign.end,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppText.monoSm(AppColors.tertiary),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        StitchCard(
                          padding: const EdgeInsets.all(AppSpacing.md),
                          clip: false,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _buildLogHeader(),
                              const SizedBox(height: AppSpacing.sm),
                              Text(
                                localized(context,
                                    'Secrets are redacted before they reach this view.'),
                                style: AppText.bodySm(
                                  AppColors.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: AppSpacing.sm),
                              _buildLogList(),
                              const SizedBox(height: AppSpacing.sm),
                              Text(
                                _versionLine,
                                style: AppText.monoSm(
                                  AppColors.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (widget.onOpenSessionLogs != null) ...[
                          const SizedBox(height: AppSpacing.sm),
                          Pressable(
                            scale: 0.98,
                            onTap: widget.onOpenSessionLogs,
                            child: (context, hovered, pressed) => Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.receipt_long_outlined,
                                  size: 15,
                                  color: hovered
                                      ? AppColors.onSurface
                                      : AppColors.onSurfaceVariant,
                                ),
                                const SizedBox(width: AppSpacing.xs),
                                Text(
                                  localized(context, 'Session logs'),
                                  style: AppText.labelLg(
                                    hovered
                                        ? AppColors.onSurface
                                        : AppColors.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: AppSpacing.lg),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 310),
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.lg),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SectionHeading('App updates'),
                          const SizedBox(height: AppSpacing.sm),
                          Pressable(
                            scale: 0.99,
                            onTap: () => Navigator.of(context)
                                .pushNamed('/updates', arguments: true),
                            child: (context, hovered, pressed) =>
                                AnimatedContainer(
                              duration: AppMotion.stateChange,
                              curve: AppMotion.stateChangeCurve,
                              padding: const EdgeInsets.all(AppSpacing.md),
                              decoration: BoxDecoration(
                                color: AppColors.surfaceContainerLow
                                    .withValues(alpha: 0.8),
                                borderRadius: AppRadius.mdAll,
                                border: Border.all(
                                  color: hovered
                                      ? AppColors.primary.withValues(
                                          alpha: 0.5,
                                        )
                                      : AppColors.onSurface.withValues(
                                          alpha: 0.1,
                                        ),
                                ),
                              ),
                              child: Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Expanded(
                                    child: Row(
                                      children: [
                                        Container(
                                          width: 36,
                                          height: 36,
                                          decoration: BoxDecoration(
                                            color: AppColors.primaryContainer
                                                .withValues(alpha: 0.2),
                                            borderRadius: AppRadius.mdAll,
                                            border: Border.all(
                                              color: AppColors.primary
                                                  .withValues(alpha: 0.35),
                                            ),
                                          ),
                                          child: const Center(
                                            child: Icon(
                                              Icons.system_update,
                                              size: 15,
                                              color: AppColors.primary,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(
                                          width: AppSpacing.md,
                                        ),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                localized(context,
                                                    'Updates & Check for updates'),
                                                style: AppText.titleMd(
                                                  AppColors.onSurface,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                              Text(
                                                'Connective Android · ${_updateStatusText()}',
                                                style: AppText.monoSm(
                                                  AppColors.onSurfaceVariant,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: AppSpacing.md),
                                  const Icon(
                                    Icons.chevron_right,
                                    size: 15,
                                    color: AppColors.onSurfaceVariant,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: StitchTopHeader(
              title: context.l10n.settingsTitle,
              connected: ConnectionStates.isConnected(
                store.connectionState,
              ),
              backLabel: 'Back to dashboard',
              onBack: () => backToNamed(context, '/', popIfPossible: true),
            ),
          ),
          if (store.lastError != null)
            Positioned(
              top: 76,
              left: AppSpacing.lg,
              right: AppSpacing.lg,
              child: ErrorBanner(
                  message: store.lastError!, onDismiss: store.dismissError),
            ),
        ],
      ),
    );
  }

  Widget _mtuPresetButton(int value) {
    final scheme = Theme.of(context).colorScheme;
    // Highlight derives from the STORE (backend-confirmed) value,
    // never optimistic local state: a rejected/failed save must not
    // leave the preset claiming the new MTU is active.
    final active = store.settings.mtu == value;
    return Pressable(
      scale: 0.95,
      onTap: () {
        _mtuDebounce?.cancel();
        _mtuController.text = '$value';
        store.updateSettings(store.settings.copyWith(mtu: value));
      },
      child: (context, hovered, pressed) => AnimatedContainer(
        duration: AppMotion.stateChange,
        curve: AppMotion.stateChangeCurve,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: 2,
        ),
        decoration: BoxDecoration(
          color: active
              ? scheme.primaryContainer.withValues(alpha: 0.2)
              : AppColors.surfaceContainer,
          borderRadius: AppRadius.smAll,
          border: Border.all(
            color: active
                ? scheme.primary.withValues(alpha: 0.4)
                : hovered
                    ? scheme.primary.withValues(alpha: 0.5)
                    : AppColors.onSurface.withValues(alpha: 0.1),
          ),
        ),
        child: Text(
          '$value',
          style: AppText.monoSm(
            active
                ? scheme.primary
                : (hovered ? AppColors.onSurface : AppColors.onSurfaceVariant),
          ),
        ),
      ),
    );
  }

  Widget _buildLogHeader() {
    Widget chip(String level) {
      final active = _logFilter == level;
      return Pressable(
        scale: 0.95,
        onTap: () => setState(() => _logFilter = level),
        child: (context, hovered, pressed) => AnimatedContainer(
          duration: AppMotion.stateChange,
          curve: AppMotion.stateChangeCurve,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: 4,
          ),
          decoration: BoxDecoration(
            color: active
                ? AppColors.primaryContainer
                : AppColors.surfaceContainer,
            borderRadius: AppRadius.fullAll,
          ),
          child: Text(
            level == 'ALL' ? 'All' : level,
            style: AppText.labelSm(
              active
                  ? AppColors.onPrimaryContainer
                  : hovered
                      ? AppColors.onSurface
                      : AppColors.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.xs,
      runSpacing: AppSpacing.xs,
      children: [
        Wrap(
          spacing: AppSpacing.xs,
          runSpacing: AppSpacing.xs,
          children: [
            chip('ALL'),
            chip('INFO'),
            chip('WARN'),
            chip('ERROR'),
          ],
        ),
        Pressable(
          scale: 0.95,
          onTap: () {
            final lines = [
              for (final e in _filteredLogs())
                '${_clock(e.at)} [${e.levelName}] ${e.message.replaceAll(_ansiPattern, '')}',
            ];
            Clipboard.setData(ClipboardData(text: lines.join('\n')));
            setState(() => _logCopied = true);
            Future<void>.delayed(const Duration(milliseconds: 1200), () {
              if (mounted) setState(() => _logCopied = false);
            });
          },
          child: (context, hovered, pressed) => AnimatedContainer(
            duration: AppMotion.stateChange,
            curve: AppMotion.stateChangeCurve,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: 4,
            ),
            decoration: BoxDecoration(
              color: AppColors.surfaceContainer,
              borderRadius: AppRadius.fullAll,
              border: Border.all(
                color: AppColors.onSurface.withValues(alpha: 0.1),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  _logCopied ? Icons.check : Icons.content_copy,
                  size: 13,
                  color: hovered
                      ? AppColors.onSurface
                      : AppColors.onSurfaceVariant,
                ),
                const SizedBox(width: AppSpacing.xs),
                Text(
                  _logCopied ? 'Copied' : 'Copy',
                  style: AppText.labelSm(
                    hovered ? AppColors.onSurface : AppColors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  static final RegExp _ansiPattern = RegExp(
    r'(?:\x1B\[[0-9;?]*[ -/]*[@-~])|(?:\[[0-9;]*m)',
  );

  List<LogEntry> _filteredLogs() {
    return store.visibleLogs.reversed
        .where((e) => _logFilter == 'ALL' || e.levelName == _logFilter)
        .take(50)
        .toList();
  }

  String _updateStatusText() {
    final svc = widget.updateService;
    if (svc == null) return 'Up to date';
    if (svc.checking) return 'Checking…';
    final rel = svc.available;
    if (rel != null) return 'Update available · v${rel.version}';
    if (svc.error != null) return 'Could not check lately';
    return 'Up to date';
  }

  static String _clock(DateTime at) => '${at.hour.toString().padLeft(2, '0')}:'
      '${at.minute.toString().padLeft(2, '0')}:'
      '${at.second.toString().padLeft(2, '0')}';

  Widget _buildLogList() {
    final entries = [
      for (final e in _filteredLogs())
        (
          e.levelName,
          _clock(e.at),
          e.message.replaceAll(_ansiPattern, ''),
          switch (e.levelName) {
            'ERROR' => AppColors.error,
            'WARN' => AppColors.secondary,
            'INFO' => AppColors.tertiary,
            _ => AppColors.onSurfaceVariant,
          },
        ),
    ];
    return Container(
      padding: const EdgeInsets.all(AppSpacing.sm),
      decoration: BoxDecoration(
        color: AppColors.surfaceDim.withValues(alpha: 0.8),
        borderRadius: AppRadius.baseAll,
        border: Border.all(color: AppColors.onSurface.withValues(alpha: 0.1)),
      ),
      child: Column(
        children: [
          if (entries.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              child: Text(
                localized(context, 'No log entries yet'),
                style: AppText.monoSm(AppColors.onSurfaceVariant),
              ),
            ),
          for (final entry in entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Container(
                decoration: BoxDecoration(
                  border: Border(left: BorderSide(width: 2, color: entry.$4)),
                ),
                child: Padding(
                  padding: const EdgeInsets.only(left: AppSpacing.sm),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.$2,
                        style: AppText.monoSm(AppColors.onSurfaceVariant)
                            .copyWith(fontFeatures: AppText.tabularNums),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Text(entry.$1, style: AppText.monoSm(entry.$4)),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          entry.$3,
                          style: AppText.monoSm(AppColors.onSurface),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Split-tunneling app picker bottom sheet.
class _AppPickerDialog extends StatefulWidget {
  const _AppPickerDialog({
    required this.lookup,
    required this.title,
    required this.apps,
    required this.onToggle,
    required this.onClose,
    this.onAddPackage,
  });

  final String title;
  final List<_PickerApp> apps;
  final ValueChanged<_PickerApp> onToggle;
  final VoidCallback onClose;

  /// Manual add-by-package-name (apps the launchable query hides).
  final Future<_PickerApp> Function(String pkg) lookup;
  final ValueChanged<_PickerApp>? onAddPackage;

  @override
  State<_AppPickerDialog> createState() => _AppPickerDialogState();
}

class _AppPickerDialogState extends State<_AppPickerDialog> {
  String _query = '';
  late List<_PickerApp> _localApps;
  final TextEditingController _addCtrl = TextEditingController();
  String? _addError;

  @override
  void dispose() {
    _addCtrl.dispose();
    super.dispose();
  }

  static String? _normalizePkg(String raw) {
    final pkg = raw.trim().toLowerCase();
    if (pkg.isEmpty || pkg.length > 255 || !pkg.contains('.')) return null;
    if (pkg.startsWith('.') || pkg.endsWith('.') || pkg.contains('..')) {
      return null;
    }
    for (final seg in pkg.split('.')) {
      if (seg.isEmpty || seg.length > 63) return null;
      for (var i = 0; i < seg.length; i++) {
        final c = seg.codeUnitAt(i);
        final letter = c >= 0x61 && c <= 0x7A;
        final digit = c >= 0x30 && c <= 0x39;
        if (!(letter || c == 0x5F || (digit && i > 0))) return null;
      }
    }
    return pkg;
  }

  /// Apps whose check box was ticked during this session (the markup adds
  /// `animate-radio-pop` only on toggle, not to the initial selection).
  final Set<String> _poppedPackages = {};

  @override
  void initState() {
    super.initState();
    _localApps = List.of(widget.apps);
  }

  @override
  Widget build(BuildContext context) {
    final visible = _localApps
        .where((a) =>
            _query.isEmpty ||
            a.name.toLowerCase().contains(_query) ||
            a.packageId.contains(_query))
        .toList();
    final selectedCount = _localApps.where((a) => a.selected).length;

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
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.title,
                      style: AppText.headlineMd(AppColors.onSurface),
                    ),
                    Text(
                      'Tap apps to include in the split-tunneling rule',
                      style: AppText.bodySm(AppColors.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              CircleIconButton(
                icon: Icons.close,
                size: 32,
                iconSize: 15,
                background: AppColors.surfaceContainer,
                iconColor: AppColors.onSurfaceVariant,
                borderAlpha: 0,
                hoverBorderPrimary: false,
                onTap: widget.onClose,
                semanticLabel: 'Close app picker',
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          StitchSearchField(
            hint: 'Search installed apps',
            fillAlpha: 1,
            borderAlpha: 0.15,
            verticalPadding: 6,
            onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
          ),
          if (widget.onAddPackage != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('android-new-split-add-field'),
                    controller: _addCtrl,
                    style: AppText.bodyMd(AppColors.onSurface),
                    cursorColor: AppColors.primary,
                    decoration: InputDecoration(
                      hintText: 'Add by package name (e.g. org.example.app)',
                      hintStyle: AppText.bodySm(AppColors.onSurfaceVariant),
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
                ),
                const SizedBox(width: AppSpacing.sm),
                Pressable(
                  scale: 0.95,
                  onTap: () async {
                    final pkg = _normalizePkg(_addCtrl.text);
                    if (pkg == null) {
                      setState(() => _addError =
                          'Enter an Android package name like "org.mozilla.firefox".');
                      return;
                    }
                    if (_localApps.any((a) => a.packageId == pkg)) {
                      setState(
                          () => _addError = '"$pkg" is already in the list.');
                      return;
                    }
                    final app = await widget.lookup(pkg);
                    if (!context.mounted ||
                        ModalRoute.of(context)?.isCurrent != true ||
                        _localApps.any((a) => a.packageId == pkg)) {
                      return;
                    }
                    setState(() {
                      _addError = null;
                      _localApps.add(app);
                      _addCtrl.clear();
                    });
                    widget.onAddPackage!(app);
                  },
                  child: (context, hovered, pressed) => Text(
                    'Add',
                    style: AppText.labelLg(AppColors.primary),
                  ),
                ),
              ],
            ),
            if (_addError != null) ...[
              const SizedBox(height: AppSpacing.xs),
              ErrorBanner(
                message: _addError!,
                onDismiss: () => setState(() => _addError = null),
              ),
            ],
          ],
          const SizedBox(height: AppSpacing.md),
          Container(
            constraints: const BoxConstraints(maxHeight: 256),
            decoration: BoxDecoration(
              color: AppColors.surfaceDim.withValues(alpha: 0.7),
              borderRadius: AppRadius.mdAll,
              border: Border.all(
                color: AppColors.onSurface.withValues(alpha: 0.1),
              ),
            ),
            clipBehavior: Clip.hardEdge,
            child: ListView.separated(
              primary: false,
              shrinkWrap: true,
              itemCount: visible.length,
              separatorBuilder: (_, __) => const CardDivider(),
              itemBuilder: (_, i) => _appRow(visible[i]),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '$selectedCount selected',
                style: AppText.monoSm(AppColors.onSurfaceVariant)
                    .copyWith(fontFeatures: AppText.tabularNums),
              ),
              Pressable(
                scale: 0.96,
                onTap: widget.onClose,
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
                    'Done',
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

  Widget _appRow(_PickerApp app) {
    return Pressable(
      scale: 0.99,
      onTap: () {
        widget.onToggle(app);
        setState(() {
          if (!app.selected) _poppedPackages.add(app.packageId);
          _localApps = _localApps
              .map(
                (a) => a.packageId == app.packageId
                    ? a.copyWith(selected: !a.selected)
                    : a,
              )
              .toList();
        });
      },
      child: (context, hovered, pressed) => AnimatedContainer(
        duration: AppMotion.stateChange,
        color: hovered
            ? AppColors.surfaceContainer.withValues(alpha: 0.6)
            : Colors.transparent,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Expanded(
              child: Row(
                children: [
                  AppLogo(app.identity.icon, size: 32),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(app.name,
                            style: AppText.titleMd(AppColors.onSurface),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis),
                        Text(
                          app.packageId,
                          style: AppText.monoSm(AppColors.onSurfaceVariant),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            if (app.selected)
              TweenAnimationBuilder<double>(
                key: ValueKey('check-${app.packageId}'),
                tween: Tween(begin: 0, end: 1),
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 200),
                builder: (context, t, child) {
                  final double scale;
                  if (!_poppedPackages.contains(app.packageId)) {
                    scale = 1;
                  } else if (t < 0.7) {
                    scale = 0.4 +
                        0.75 *
                            AppMotion.radioPopCurve
                                .transform((t / 0.7).clamp(0.0, 1.0));
                  } else {
                    scale = 1.15 -
                        0.15 *
                            AppMotion.radioPopCurve
                                .transform(((t - 0.7) / 0.3).clamp(0.0, 1.0));
                  }
                  return Transform.scale(scale: scale, child: child);
                },
                child: Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    color: AppColors.primaryContainer,
                    borderRadius: AppRadius.xsAll,
                  ),
                  child: const Center(
                    child: Icon(
                      Icons.check,
                      size: 13,
                      color: AppColors.onPrimaryContainer,
                    ),
                  ),
                ),
              )
            else
              Container(
                width: 20,
                height: 20,
                decoration: BoxDecoration(
                  borderRadius: AppRadius.xsAll,
                  border: Border.all(color: AppColors.outline),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
