import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import '../../services/clipboard.dart';
import '../../l10n/labels.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/connection_state.dart';
import '../../services/android_bridge.dart';
import '../../services/android_update_service.dart';
import '../../state/app_store.dart';
import '../../widgets/guide_label.dart';

import '../theme/app_tokens.dart';
import '../widgets/common.dart';

/// Updates (stitch_project_interface_redesign(9)). Live-wired to
/// [AndroidUpdateService]: the check button runs a real GitHub
/// release check, then installs the APK asset when one is published.
class UpdatesScreen extends StatefulWidget {
  const UpdatesScreen({
    super.key,
    required this.store,
    required this.bridge,
    required this.updateService,
    this.onCloseApp,
    this.openedFromSettings = false,
  });

  final AppStore store;
  final AndroidBridge bridge;
  final AndroidUpdateService updateService;
  final VoidCallback? onCloseApp;

  /// True when pushed over Settings (settings "App updates" row), so the
  /// back button to Settings is a plain pop.
  final bool openedFromSettings;

  @override
  State<UpdatesScreen> createState() => _UpdatesScreenState();
}

class _UpdatesScreenState extends State<UpdatesScreen> {
  AndroidUpdateService get svc => widget.updateService;

  bool _autoSync = true;
  String _currentVersion = '6.1.4';
  String _libboxVersion = '1.14.9';
  String _singboxVersion = '1.14.9';
  String _flushLabel = 'Flush DNS';
  String _exportLabel = 'Export';

  Timer? _flushTimer;
  Timer? _exportTimer;

  bool get _checking => svc.checking || svc.downloading;

  String get _lastChecked {
    final at = svc.lastChecked;
    if (at == null) return 'Not checked yet';
    final diff = DateTime.now().difference(at);
    if (diff.inMinutes < 1) return 'Last checked: Just now';
    final hh = at.hour.toString().padLeft(2, '0');
    final mm = at.minute.toString().padLeft(2, '0');
    return 'Last checked: Today, $hh:$mm';
  }

  @override
  void initState() {
    super.initState();
    svc.addListener(_onSvc);
    // Rebuild on store errors too (error banner under the header).
    widget.store.addListener(_onSvc);
    _load();
  }

  Future<void> _load() async {
    await svc.loadPrefs();
    _autoSync = await svc.autoSyncEnabled();
    try {
      final info = await widget.bridge.debugInfo();
      final v = info['versionName']?.toString();
      if (v != null && v.isNotEmpty) _currentVersion = v;
      _libboxVersion = info['libboxVersion']?.toString() ?? _libboxVersion;
      final eng = info['engine'];
      if (eng is Map && eng['singBox'] != null) {
        _singboxVersion = eng['singBox'].toString();
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {});
    // Auto-check on open when enabled and the last check is stale
    // (service-side hourly bound still applies to repeated opens).
    final last = svc.lastChecked;
    final due = last == null ||
        DateTime.now().difference(last) >= const Duration(hours: 1);
    if (svc.autoCheck && due) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) svc.check();
      });
    }
  }

  void _onSvc() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    svc.removeListener(_onSvc);
    widget.store.removeListener(_onSvc);
    _flushTimer?.cancel();
    _exportTimer?.cancel();
    super.dispose();
  }

  void _onPrimaryAction() {
    if (_checking) return;
    if (svc.available != null) {
      svc.install();
    } else {
      svc.check();
    }
  }

  void _flushDns() {
    // No cache-only flush exists in the engine: rebuilding the
    // tunnel (reconnectToApply: disconnect+connect) recreates its
    // resolver state. store.reconnect() only re-dials IPC and
    // would leave resolver state untouched. "Cleared" is claimed
    // ONLY when a reconnect was actually triggered (bug47: it used
    // to flash Cleared while doing nothing at all).
    _flushTimer?.cancel();
    if (widget.store.connectionState == 'connected') {
      widget.store.reconnectToApply();
      setState(() => _flushLabel = 'Reconnecting…');
    } else {
      setState(() => _flushLabel = 'Connect first');
    }
    _flushTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _flushLabel = 'Flush DNS');
    });
  }

  Future<void> _exportConfig() async {
    final store = widget.store;
    final activeId = store.activeServerId.isNotEmpty
        ? store.activeServerId
        : store.selectedServerId;
    final link = activeId.isEmpty ? null : await store.exportServer(activeId);
    await copySensitive(jsonEncode({
      'settings': store.settings.toJson(),
      'server': link,
    }));
    _exportTimer?.cancel();
    if (!mounted) return;
    setState(() => _exportLabel = 'Exported');
    _exportTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _exportLabel = 'Export');
    });
  }

  @override
  Widget build(BuildContext context) {
    return StitchScaffold(
      topGlowAlpha: 0.10,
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
                        const SectionHeading('App version'),
                        const SizedBox(height: AppSpacing.sm),
                        _appVersionCard(),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 80),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SectionHeading('Release channel',
                            guide: SettingGuide.channel),
                        const SizedBox(height: AppSpacing.sm),
                        StitchCard(
                          child: Column(
                            children: [
                              RadioRow(
                                title: 'Stable',
                                subtitle:
                                    'Recommended tested releases and core patches',
                                selected: svc.channel == 'stable',
                                onTap: () => svc.setChannel('stable'),
                              ),
                              const CardDivider(),
                              RadioRow(
                                title: 'Beta',
                                subtitle:
                                    'Early access builds and singbox previews',
                                selected: svc.channel == 'beta',
                                onTap: () => svc.setChannel('beta'),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 140),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SectionHeading('Automatic updates'),
                        const SizedBox(height: AppSpacing.sm),
                        StitchCard(
                          child: Column(
                            children: [
                              _switchRow(
                                title: 'Auto-check on Wi-Fi',
                                subtitle:
                                    'Check for app and core updates in background',
                                value: svc.autoCheck,
                                onChanged: svc.setAutoCheck,
                              ),
                              const CardDivider(),
                              _switchRow(
                                title: 'Auto-sync subscriptions',
                                guide: SettingGuide.sync,
                                subtitle:
                                    'Refresh server list and quota every 12 hours',
                                value: _autoSync,
                                onChanged: (v) {
                                  setState(() => _autoSync = v);
                                  svc.setAutoSync(v);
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
                    delay: const Duration(milliseconds: 200),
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
                              SectionHeading(
                                'Release notes · v${svc.available?.version ?? _currentVersion}',
                                paddingHorizontal: 0,
                              ),
                              Text(
                                'Latest',
                                style: AppText.monoSm(AppColors.primary),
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
                              for (var i = 0; i < _noteLines().length; i++) ...[
                                if (i > 0)
                                  const SizedBox(height: AppSpacing.sm),
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Padding(
                                      padding: EdgeInsets.only(top: 2),
                                      child: Icon(
                                        Icons.check_circle_outlined,
                                        size: 14,
                                        color: AppColors.tertiary,
                                      ),
                                    ),
                                    const SizedBox(width: AppSpacing.sm),
                                    Expanded(
                                      child: Text(
                                        _noteLines()[i],
                                        style: AppText.bodySm(
                                          AppColors.onSurface,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xl),
                  EntranceSection(
                    delay: const Duration(milliseconds: 250),
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: AppSpacing.lg),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SectionHeading('Maintenance'),
                          const SizedBox(height: AppSpacing.sm),
                          StitchCard(
                            child: Column(
                              children: [
                                _maintenanceRow(
                                  title: 'Flush DNS cache',
                                  subtitle:
                                      'Restart the tunnel to clear local resolver entries',
                                  label: _flushLabel,
                                  onTap: _flushDns,
                                ),
                                const CardDivider(),
                                _maintenanceRow(
                                  title: 'Export config',
                                  subtitle:
                                      'Copy active profile and routing rules to clipboard',
                                  label: _exportLabel,
                                  onTap: _exportConfig,
                                ),
                                const CardDivider(),
                                _maintenanceRow(
                                  title: 'Close app',
                                  subtitle:
                                      'Disconnect and stop the app completely',
                                  label: 'Close',
                                  onTap: () => widget.onCloseApp?.call(),
                                ),
                              ],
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
              title: context.l10n.updatesTitle,
              connected: ConnectionStates.isConnected(
                widget.store.connectionState,
              ),
              backLabel: 'Back to settings',
              onBack: () {
                if (widget.openedFromSettings &&
                    Navigator.of(context).canPop()) {
                  Navigator.of(context).pop();
                } else {
                  backToNamed(context, '/settings', popIfPossible: false);
                }
              },
            ),
          ),
          if (widget.store.lastError != null)
            Positioned(
              top: 76,
              left: AppSpacing.lg,
              right: AppSpacing.lg,
              child: ErrorBanner(
                  message: widget.store.lastError!,
                  onDismiss: widget.store.dismissError),
            ),
        ],
      ),
    );
  }

  List<String> _noteLines() {
    final body = svc.available?.body ?? '';
    final lines = [
      for (final raw in body.split('\n'))
        if (raw.trim().startsWith('- ') || raw.trim().startsWith('* '))
          raw.trim().substring(2).replaceAll('**', '').trim(),
    ];
    if (lines.isNotEmpty) return lines.take(6).toList();
    return const [
      'Iran Direct routing mode: Iranian sites direct with Shecan DNS, everything else via VPN',
      'Merged servers and subscriptions panel with per-subscription Update, Test all and Delete',
      'Hourly automatic update checks with a small sign on every tab',
    ];
  }

  Widget _appVersionCard() {
    final checking = _checking;
    // After a successful check the button briefly shows check_circle /
    // "Up to date" for 1400ms. Modelled by _justChecked below.
    return Container(
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: AppColors.surfaceContainerLow.withValues(alpha: 0.8),
        borderRadius: AppRadius.mdAll,
        border: Border.all(color: AppColors.onSurface.withValues(alpha: 0.1)),
        boxShadow: const [
          BoxShadow(
            color: Color(0xFF000000),
            blurRadius: 30,
            offset: Offset(0, 14),
            spreadRadius: -14,
          ),
        ],
      ),
      child: Column(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Row(
                  children: [
                    Container(
                      width: 48,
                      height: 48,
                      decoration: BoxDecoration(
                        color: AppColors.primaryContainer.withValues(
                          alpha: 0.2,
                        ),
                        borderRadius: AppRadius.mdAll,
                        border: Border.all(
                          color: AppColors.primary.withValues(alpha: 0.4),
                        ),
                      ),
                      child: const Center(
                        child: Icon(
                          Icons.system_update,
                          size: 24,
                          color: AppColors.primary,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Connective Android',
                            style: AppText.headlineMd(AppColors.onSurface),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          Text(
                            'v$_currentVersion · libbox $_libboxVersion',
                            style: AppText.monoSm(AppColors.onSurfaceVariant)
                                .copyWith(fontFeatures: AppText.tabularNums),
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
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.sm,
                  vertical: 2,
                ),
                decoration: BoxDecoration(
                  color: (checking
                          ? AppColors.secondaryContainer
                          : svc.available != null
                              ? AppColors.primaryContainer
                              : AppColors.tertiaryContainer)
                      .withValues(alpha: 0.2),
                  borderRadius: AppRadius.fullAll,
                  border: Border.all(
                    color: (checking
                            ? AppColors.secondary
                            : svc.available != null
                                ? AppColors.primary
                                : AppColors.tertiary)
                        .withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: checking
                            ? AppColors.secondary
                            : svc.available != null
                                ? AppColors.primary
                                : AppColors.tertiary,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Text(
                      checking
                          ? (svc.downloading ? 'Downloading' : 'Checking')
                          : svc.available != null
                              ? 'Update available'
                              : 'Up to date',
                      style: AppText.monoSm(
                        checking
                            ? AppColors.secondary
                            : svc.available != null
                                ? AppColors.primary
                                : AppColors.tertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Container(
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(
                  color: AppColors.onSurface.withValues(alpha: 0.1),
                ),
              ),
            ),
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Text(
                    _lastChecked,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.monoSm(AppColors.onSurfaceVariant)
                        .copyWith(fontFeatures: AppText.tabularNums),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Text(
                    'singbox $_singboxVersion',
                    textAlign: TextAlign.end,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppText.monoSm(AppColors.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          _CheckUpdateButton(
            checking: checking,
            downloading: svc.downloading,
            progress: svc.downloadProgress,
            availableVersion: svc.available?.version,
            onTap: _onPrimaryAction,
          ),
        ],
      ),
    );
  }

  Widget _switchRow({
    SettingGuide? guide,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                GuideLabel(title,
                    guide: guide, style: AppText.titleMd(AppColors.onSurface)),
                Text(
                  localized(context, subtitle),
                  style: AppText.bodySm(AppColors.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          StitchSwitch(
            value: value,
            onChanged: onChanged,
            semanticLabel: localized(context, title),
          ),
        ],
      ),
    );
  }

  Widget _maintenanceRow({
    required String title,
    required String subtitle,
    required String label,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(localized(context, title),
                    style: AppText.titleMd(AppColors.onSurface)),
                Text(
                  localized(context, subtitle),
                  style: AppText.bodySm(AppColors.onSurfaceVariant),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          Pressable(
            scale: 0.95,
            onTap: onTap,
            child: (context, hovered, pressed) => AnimatedContainer(
              duration: AppMotion.stateChange,
              curve: AppMotion.stateChangeCurve,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: 6,
              ),
              decoration: BoxDecoration(
                color: AppColors.surfaceContainerHigh,
                borderRadius: AppRadius.fullAll,
                border: Border.all(
                  color: hovered
                      ? AppColors.primary.withValues(alpha: 0.6)
                      : AppColors.onSurface.withValues(alpha: 0.15),
                ),
              ),
              child: Text(localized(context, label),
                  style: AppText.labelSm(AppColors.onSurface)),
            ),
          ),
        ],
      ),
    );
  }
}

/// "Check for updates" button with the markup's three phases:
/// idle (sync / "Check for updates") -> checking (spinning sync /
/// "Checking...", 700ms) -> done (check_circle / "Up to date", 1400ms)
/// -> idle again. The status badge mirrors checking vs up-to-date.
class _CheckUpdateButton extends StatefulWidget {
  const _CheckUpdateButton({
    required this.checking,
    required this.onTap,
    this.downloading = false,
    this.progress,
    this.availableVersion,
  });

  final bool checking;
  final bool downloading;
  final double? progress;
  final String? availableVersion;
  final VoidCallback onTap;

  @override
  State<_CheckUpdateButton> createState() => _CheckUpdateButtonState();
}

class _CheckUpdateButtonState extends State<_CheckUpdateButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _spin;
  bool _justChecked = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _spin = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 700),
    );
  }

  // Reduced motion: never start the spin ticker (bug50);
  // the sync icon renders static instead.
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = MediaQuery.of(context).disableAnimations;
    if (reduced) {
      _spin.stop();
    } else if (widget.checking && !_spin.isAnimating) {
      _spin.repeat();
    }
  }

  @override
  void didUpdateWidget(_CheckUpdateButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.checking && !oldWidget.checking) {
      if (!MediaQuery.of(context).disableAnimations) _spin.repeat();
    } else if (!widget.checking && oldWidget.checking) {
      _spin.stop();
      setState(() => _justChecked = true);
      _timer?.cancel();
      _timer = Timer(const Duration(milliseconds: 1400), () {
        if (mounted) setState(() => _justChecked = false);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _spin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final showDone =
        _justChecked && !widget.checking && widget.availableVersion == null;
    final String label;
    if (widget.downloading) {
      final pct = widget.progress == null
          ? null
          : ' ${(widget.progress! * 100).round()}%';
      label = 'Downloading…$pct';
    } else if (widget.availableVersion != null) {
      label = 'Update to v${widget.availableVersion}';
    } else if (widget.checking) {
      label = 'Checking...';
    } else {
      label = showDone ? 'Up to date' : 'Check for updates';
    }
    return Pressable(
      scale: 0.98,
      onTap: widget.onTap,
      child: (context, hovered, pressed) => AnimatedContainer(
        duration: AppMotion.stateChange,
        curve: AppMotion.stateChangeCurve,
        width: double.infinity,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.sm,
        ),
        decoration: BoxDecoration(
          color: hovered
              ? AppColors.primary.withValues(alpha: 0.9)
              : AppColors.primaryContainer,
          borderRadius: AppRadius.fullAll,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (widget.checking)
              AnimatedBuilder(
                animation: _spin,
                builder: (context, child) => Transform.rotate(
                  angle: _spin.value * 2 * math.pi,
                  child: child,
                ),
                child: Icon(
                  Icons.sync,
                  size: 15,
                  color: hovered
                      ? AppColors.onPrimary
                      : AppColors.onPrimaryContainer,
                ),
              )
            else
              Icon(
                widget.downloading || widget.availableVersion != null
                    ? Icons.system_update
                    : showDone
                        ? Icons.check_circle_outlined
                        : Icons.sync,
                size: 15,
                color: hovered
                    ? AppColors.onPrimary
                    : AppColors.onPrimaryContainer,
              ),
            const SizedBox(width: AppSpacing.sm),
            Text(
              label,
              style: AppText.labelLg(
                hovered ? AppColors.onPrimary : AppColors.onPrimaryContainer,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
