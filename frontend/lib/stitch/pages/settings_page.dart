import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../state.dart';
import '../live_state.dart';
import '../../widgets/sudo_setting.dart';
import '../../widgets/guide_label.dart';
import '../../widgets/appearance_editor.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// code3.html — Connective Settings.
class SettingsPage extends StatefulWidget {
  final ConnectiveState state;
  final ValueChanged<int> onNavigate;
  const SettingsPage(
      {super.key, required this.state, required this.onNavigate});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  // .setting-switch initial aria-checked in HTML, in order:
  bool _launchStartup = true;
  bool _autoConnect = true;
  bool _minTray = false;
  bool _notifications = true;
  bool _allowLan = false;
  bool _autoSync = true;

  final TextEditingController _port = TextEditingController(text: '10808');
  String _updateLabel = 'Check Now';
  Timer? _timer1;
  Timer? _timer2;
  Timer? _portDebounce;

  // Live values (adapter) win over demo-local state when present.
  bool get _launchNow => widget.state.launchOnLoginState ?? _launchStartup;
  bool get _autoConnectNow => widget.state.liveAutoConnect ?? _autoConnect;
  bool get _minTrayNow => widget.state.trayMode ?? _minTray;
  bool get _allowLanNow => widget.state.liveAllowLan ?? _allowLan;
  bool get _notificationsNow =>
      widget.state.liveNotifications ?? _notifications;
  // Subscription auto-sync — NOT the app-update auto-check this
  // switch previously (wrongly) toggled.
  bool get _autoSyncNow => widget.state.liveAutoSyncSubs ?? _autoSync;

  @override
  void initState() {
    super.initState();
    final port = widget.state.liveMixedPort;
    if (port != null) _port.text = '$port';
  }

  void _checkUpdate() {
    if (_updateLabel != 'Check Now') return;
    setState(() => _updateLabel = 'Checking...');
    _timer1 = Timer(const Duration(milliseconds: 600), () {
      if (!mounted) return;
      setState(() => _updateLabel = 'Up to date');
      _timer2 = Timer(const Duration(milliseconds: 1200), () {
        if (!mounted) return;
        setState(() => _updateLabel = 'Check Now');
      });
    });
  }

  @override
  void dispose() {
    _timer1?.cancel();
    _timer2?.cancel();
    _portDebounce?.cancel();
    _port.dispose();
    super.dispose();
  }

  Widget _sw(bool v, VoidCallback toggle, String label) => ConnectiveSwitch(
        value: v,
        semanticsLabel: label,
        onChanged: toggle,
      );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    return ConnectivePageShell(
      currentIndex: 2,
      title: 'Settings',
      state: widget.state,
      onNavigate: widget.onNavigate,
      child: SingleChildScrollView(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1480),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 24),
              child: IntrinsicHeight(
                  child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Panel(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const SectionHeading(
                                  Icons.tune_rounded, 'General & Startup'),
                              const SizedBox(height: 16),
                              InnerGroup(
                                children: [
                                  if (widget.state.onThemeChanged != null)
                                    SettingRow(
                                        title: 'Appearance',
                                        subtitle: 'App theme',
                                        trailing: DropdownButton<String>(
                                          value: widget.state.themeMode,
                                          items: [
                                            for (final mode in [
                                              'system',
                                              'light',
                                              'dark'
                                            ])
                                              DropdownMenuItem(
                                                  value: mode,
                                                  child: Text(
                                                      mode[0].toUpperCase() +
                                                          mode.substring(1)))
                                          ],
                                          onChanged: (mode) {
                                            if (mode != null) {
                                              widget
                                                  .state.onThemeChanged!(mode);
                                            }
                                          },
                                        )),
                                  if (widget.state case StitchLiveState live)
                                    SettingRow(
                                        title: 'Dashboard appearance',
                                        subtitle:
                                            'Accent color, connection button and server spacing',
                                        trailing: PillButton(
                                            label: 'Customize',
                                            icon: Icons.palette_outlined,
                                            onPressed: () => editAppearance(
                                                context, live.store.insights))),
                                  SettingRow(
                                    title: 'Launch on system startup',
                                    subtitle:
                                        'Start Connective automatically when you sign in',
                                    trailing: _sw(_launchNow, () {
                                      final v = !_launchNow;
                                      setState(() => _launchStartup = v);
                                      widget.state.onLaunchOnLoginChanged
                                          ?.call(v);
                                    }, 'Launch on system startup'),
                                  ),
                                  SettingRow(
                                    title: 'Auto-connect on launch',
                                    subtitle: widget.state.isLive
                                        ? 'Reconnect to the last active node (${widget.state.activeNode})'
                                        : 'Reconnect to the last active node (Netherlands-2)',
                                    trailing: _sw(_autoConnectNow, () {
                                      final v = !_autoConnectNow;
                                      setState(() => _autoConnect = v);
                                      widget.state.onAutoConnectChanged
                                          ?.call(v);
                                    }, 'Auto-connect on launch'),
                                  ),
                                  SettingRow(
                                    title: 'Minimize to system tray',
                                    subtitle:
                                        'Keep running when minimized or closed. Use the tray menu to restore or exit.',
                                    trailing: _sw(_minTrayNow, () {
                                      final v = !_minTrayNow;
                                      setState(() => _minTray = v);
                                      widget.state.onTrayModeChanged?.call(v);
                                    }, 'Minimize to system tray'),
                                  ),
                                  SettingRow(
                                    title: 'Notifications',
                                    subtitle:
                                        'Status changes: connected, disconnected, failover',
                                    trailing: _sw(_notificationsNow, () {
                                      final v = !_notificationsNow;
                                      setState(() => _notifications = v);
                                      widget.state.onNotificationsChanged
                                          ?.call(v);
                                    }, 'Notifications'),
                                  ),
                                  if (Platform.isLinux &&
                                      widget.state is StitchLiveState)
                                    SudoSetting(
                                        (widget.state as StitchLiveState)
                                            .store),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 18),
                        Panel(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Wrap(
                                alignment: WrapAlignment.spaceBetween,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  const SectionHeading(
                                      Icons.lan_outlined, 'Proxy Core & Ports'),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: C.sm, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: context.palette.success
                                          .withValues(alpha: 0.20),
                                      borderRadius:
                                          BorderRadius.circular(C.rSm),
                                      border: Border.all(
                                          color: context.palette.success
                                              .withValues(alpha: 0.30)),
                                    ),
                                    child: Text('sing-box 1.11',
                                        style: T.monoSm(
                                            color: context.palette.success)),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 16),
                              InnerGroup(
                                children: [
                                  SettingRow(
                                    title: 'Mixed SOCKS5 / HTTP port',
                                    guide: SettingGuide.port,
                                    subtitle:
                                        'Local inbound port for system proxy & CLI tools',
                                    trailing: SizedBox(
                                        width: 96,
                                        child: DarkTextField(
                                            controller: _port,
                                            number: true,
                                            keyboardType: TextInputType.number,
                                            opacity: 1,
                                            onChanged: (v) {
                                              // Debounce: per-keystroke
                                              // IPC writes lost races
                                              // and spammed the daemon.
                                              _portDebounce?.cancel();
                                              _portDebounce = Timer(
                                                  const Duration(
                                                      milliseconds: 600), () {
                                                final n =
                                                    int.tryParse(v.trim());
                                                if (n != null &&
                                                    n > 0 &&
                                                    n <= 65535) {
                                                  widget
                                                      .state.onMixedPortChanged
                                                      ?.call(n);
                                                }
                                              });
                                            })),
                                  ),
                                  SettingRow(
                                    title: 'Allow LAN connections',
                                    guide: SettingGuide.lan,
                                    subtitle:
                                        'Bind local inbound to 0.0.0.0 for devices on Wi-Fi',
                                    trailing: _sw(_allowLanNow, () {
                                      final v = !_allowLanNow;
                                      setState(() => _allowLan = v);
                                      widget.state.onAllowLanChanged?.call(v);
                                    }, 'Allow LAN connections'),
                                  ),
                                  SettingRow(
                                    title: 'Real delay test URL',
                                    guide: SettingGuide.delay,
                                    subtitle:
                                        'Requested through each server configuration',
                                    trailing: Flexible(
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: C.sm, vertical: C.xs),
                                        decoration: BoxDecoration(
                                          color: context.palette.surfaceHover,
                                          borderRadius:
                                              BorderRadius.circular(C.rSm),
                                          border: Border.all(
                                              color: context.palette.border),
                                        ),
                                        child: Text(
                                            widget.state.liveTestUrlText ??
                                                'cp.cloudflare.com/generate_204',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: T.monoSm(
                                                color: context
                                                    .palette.textSecondary)),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 18),
                  Expanded(
                    // HTML: flex flex-col justify-between (Maintenance at bottom)
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Panel(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const SectionHeading(Icons.sync_rounded,
                                  'Subscriptions & Updates'),
                              const SizedBox(height: 16),
                              InnerGroup(
                                children: [
                                  SettingRow(
                                    title: 'Active profile',
                                    subtitle: widget.state.liveSubscription ==
                                            null
                                        ? 'شلنگگ · 18 servers · Expires Jan 9, 2027'
                                        : '${widget.state.liveSubscription!.name} · ${widget.state.liveSubscription!.detail}',
                                    monoSubtitle: true,
                                    trailing: PillButton(
                                        label: 'Export Config',
                                        onPressed: () => widget
                                            .state.onExportConfig
                                            ?.call(context)),
                                  ),
                                  SettingRow(
                                    title: 'Auto-sync subscription',
                                    guide: SettingGuide.sync,
                                    subtitle:
                                        'Refresh server list and quota every 24 hours',
                                    trailing: _sw(_autoSyncNow, () {
                                      final v = !_autoSyncNow;
                                      setState(() => _autoSync = v);
                                      widget.state.onAutoSyncSubsChanged
                                          ?.call(v);
                                    }, 'Auto-sync subscription'),
                                  ),
                                  SettingRow(
                                    title: 'Check for app updates',
                                    subtitle: widget.state.isLive
                                        ? widget.state.updateSubtitle
                                        : 'Connective Desktop v6.1.4 (latest)',
                                    monoSubtitle: true,
                                    trailing: AnimatedSize(
                                        alignment: Alignment.centerRight,
                                        curve: C.easeStateChange,
                                        duration: motionDuration(context),
                                        child: PillButton(
                                            key: const Key(
                                                'settings-check-updates'),
                                            label: widget.state.isLive
                                                ? widget.state.updateButtonLabel
                                                : _updateLabel,
                                            kind: PillKind.primary,
                                            onPressed: widget.state.isLive
                                                ? () => widget
                                                    .state.onCheckForUpdates
                                                    ?.call(context)
                                                : (_updateLabel == 'Check Now'
                                                    ? _checkUpdate
                                                    : null))),
                                  ),
                                  if (widget.state.updateChannel != null)
                                    SettingRow(
                                      title: 'Update channel',
                                      guide: SettingGuide.channel,
                                      subtitle:
                                          'Current version ${widget.state.updateCurrentVersion ?? '—'}',
                                      monoSubtitle: true,
                                      trailing: PopupMenuButton<String>(
                                        key: const Key(
                                            'settings-update-channel'),
                                        initialValue:
                                            widget.state.updateChannel,
                                        onSelected: (ch) => widget
                                            .state.onUpdateChannelChanged
                                            ?.call(ch),
                                        itemBuilder: (c) => const [
                                          PopupMenuItem(
                                              value: 'stable',
                                              child: Text('Stable')),
                                          PopupMenuItem(
                                              value: 'beta',
                                              child: Text('Beta')),
                                        ],
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: C.sm, vertical: C.xs),
                                          decoration: BoxDecoration(
                                            color: context.palette.surfaceHover,
                                            borderRadius:
                                                BorderRadius.circular(C.rSm),
                                            border: Border.all(
                                                color: context.palette.border),
                                          ),
                                          child: AnimatedSize(
                                              duration: motionDuration(context),
                                              curve: C.easeStateChange,
                                              child: Text(
                                                  widget.state.updateChannel!,
                                                  style: T.monoSm(
                                                      color: context.palette
                                                          .textSecondary))),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 18),
                        Panel(
                          danger: true,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text('Maintenance',
                                  style: T.headlineMd(
                                      color: context.palette.danger)),
                              const SizedBox(height: 16),
                              InnerGroup(
                                children: [
                                  SettingRow(
                                    title: 'Flush DNS cache',
                                    guide: SettingGuide.flush,
                                    subtitle:
                                        'Reconnects the tunnel to clear resolver state (brief drop)',
                                    trailing: PillButton(
                                        label: 'Reconnect + flush',
                                        onPressed: () =>
                                            widget.state.onFlushDns?.call()),
                                  ),
                                  SettingRow(
                                    title: 'Reset all settings',
                                    subtitle:
                                        'Restore default ports, routing, and dashboard layout',
                                    trailing: PillButton(
                                        label: 'Reset Defaults',
                                        kind: PillKind.danger,
                                        onPressed: () => widget
                                            .state.onResetDefaults
                                            ?.call(context)),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              )),
            ),
          ),
        ),
      ),
    );
  }
}
