import 'dart:async';

import 'package:flutter/material.dart';

import '../../widgets/app_identity.dart';
import '../../widgets/guide_label.dart';
import '../state.dart';
import '../theme.dart';
import '../widgets/common.dart';

/// code2.html — Connective Routing.
class RoutingPage extends StatefulWidget {
  final ConnectiveState state;
  final ValueChanged<int> onNavigate;
  const RoutingPage({super.key, required this.state, required this.onNavigate});

  @override
  State<RoutingPage> createState() => _RoutingPageState();
}

class _RoutingPageState extends State<RoutingPage> {
  // Own controller for the apps list (see logs_page): a bare
  // Scrollbar here binds to the page's outer scroll position, so
  // its thumb drags the page instead of this list.
  final ScrollController _appsScroll = ScrollController();
  String _routeMode = 'global';
  String _dnsMode = 'proxy';
  String _splitMode = 'bypass';
  bool _routingTun = true;
  bool _killswitch = false;

  final TextEditingController _mtu = TextEditingController(text: '1500');
  Timer? _mtuDebounce;
  final TextEditingController _addApp = TextEditingController();
  final TextEditingController _filter = TextEditingController();
  String _filterQ = '';

  final _apps = <String, int>{
    'chromium-browser': 13,
    'firefox-bin': 13,
    'ai.opencode': 8,
    'bwrap': 7,
    'cohesion': 7,
    'gdbus': 7,
    'bash': 6,
  };
  final _selected = {'chromium-browser'};
  final _identities = <String, AppIdentity?>{};
  int _generation = 0;

  // Live values (adapter) win over demo-local state when present.
  String get _routeModeNow => widget.state.liveRoutingMode ?? _routeMode;
  String get _dnsModeNow => widget.state.liveDnsMode ?? _dnsMode;
  String get _splitModeNow => widget.state.liveSplitMode ?? _splitMode;
  bool get _tunNow => widget.state.liveTun ?? _routingTun;
  bool get _killNow => widget.state.liveKillSwitch ?? _killswitch;

  List<StitchAppRow> get _appsNow =>
      widget.state.liveApps ??
      [
        for (final entry in _apps.entries)
          StitchAppRow(
              id: entry.key,
              name: entry.key,
              count: entry.value,
              checked: _selected.contains(entry.key)),
      ];

  Future<void> _resolveApps(List<String> ids) async {
    final generation = _generation;
    for (final id in ids) {
      _identities[id] = null;
    }
    final results = await AppIdentity.desktop(ids);
    if (!mounted || generation != _generation) return;
    setState(() => _identities.addAll(results));
  }

  void _refreshApps() {
    _generation++;
    setState(_identities.clear);
    widget.state.onRefreshApps?.call();
  }

  String _displayName(StitchAppRow app) =>
      AppIdentity.desktopName(app.id, _identities[app.id]?.name ?? app.name);

  void _setRoute(String v) {
    // Iran Direct sends Iranian traffic outside the tunnel, which
    // the kill switch blocks by design (backend rejects the pair).
    // Say so here — this page has no error banner of its own.
    if (v == 'iran-direct' && _killNow) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Iran Direct conflicts with the kill switch — turn it off first.'),
        ),
      );
      return;
    }
    setState(() => _routeMode = v);
    widget.state.onRoutingModeChanged?.call(v);
  }

  void _setDns(String v) {
    setState(() => _dnsMode = v);
    widget.state.onDnsModeChanged?.call(v);
  }

  void _setSplit(String v) {
    if (v != 'off' && !_tunNow) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Split tunneling needs TUN mode — enable TUN first or keep split off.'),
        ),
      );
      return;
    }
    // Same conflict pairs the backend rejects (kill switch blocks
    // non-tunnel egress; split-only voids Iran Direct): say so
    // here instead of letting the tap silently no-op.
    if (v != 'off' && _killNow) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Split tunneling conflicts with the kill switch — turn it off first.'),
        ),
      );
      return;
    }
    if (v == 'only' && _routeModeNow == 'iran-direct') {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Split "only" mode conflicts with Iran Direct — choose bypass/off or another routing mode.'),
        ),
      );
      return;
    }
    setState(() => _splitMode = v);
    widget.state.onSplitModeChanged?.call(v);
  }

  void _toggleApp(StitchAppRow app, bool v) {
    if (app.id.isNotEmpty && widget.state.onAppToggled != null) {
      widget.state.onAppToggled!(app.id, v);
    } else {
      setState(() => v ? _selected.add(app.id) : _selected.remove(app.id));
    }
  }

  void _addAppToList() {
    final val = _addApp.text.trim();
    if (val.isEmpty) return;
    if (widget.state.onAddApp != null) {
      widget.state.onAddApp!(val);
      _addApp.clear();
      return;
    }
    setState(() {
      _apps.putIfAbsent(val, () => 0);
      _selected.add(val);
      _addApp.clear();
    });
  }

  @override
  void initState() {
    super.initState();
    final mtu = widget.state.liveMtu;
    if (mtu != null) _mtu.text = '$mtu';
    // Post-frame: refreshRunningApps notifies synchronously, and
    // initState runs inside the parent's build phase — notifying the
    // shared adapter then marks mounted siblings dirty mid-build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.state.onRefreshApps?.call();
    });
  }

  @override
  void dispose() {
    _mtuDebounce?.cancel();
    _appsScroll.dispose();
    _mtu.dispose();
    _addApp.dispose();
    _filter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.state,
      builder: (context, _) => _build(context),
    );
  }

  Widget _build(BuildContext context) {
    return ConnectivePageShell(
      currentIndex: 1,
      title: 'Routing',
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
                        // Routing mode
                        Panel(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SectionHeading(
                                  Icons.alt_route_rounded, 'Routing mode',
                                  guide: SettingGuide.routing),
                              const SizedBox(height: 16),
                              InnerGroup(
                                children: [
                                  RadioOption(
                                    icon: Icons.public,
                                    title: 'Global',
                                    subtitle:
                                        'Almost everything goes through the proxy',
                                    active: _routeModeNow == 'global',
                                    onTap: () => _setRoute('global'),
                                  ),
                                  RadioOption(
                                    icon: Icons.account_tree_outlined,
                                    title: 'Rules',
                                    subtitle:
                                        'Bypass LAN/private, route the rest by rule',
                                    active: _routeModeNow == 'rules',
                                    onTap: () => _setRoute('rules'),
                                  ),
                                  RadioOption(
                                    icon: Icons.flag_outlined,
                                    title: 'Iran Direct',
                                    subtitle:
                                        'Iranian sites direct (Shecan DNS), rest via VPN',
                                    active: _routeModeNow == 'iran-direct',
                                    onTap: () => _setRoute('iran-direct'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: C.md),
                        // TUN & Interface MTU
                        Panel(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const SectionHeading(
                                  Icons.shield_outlined, 'TUN'),
                              const SizedBox(height: 16),
                              InnerGroup(
                                children: [
                                  SettingRow(
                                    icon: Icons.shield_outlined,
                                    title: 'Enable TUN',
                                    guide: SettingGuide.tun,
                                    subtitle:
                                        'Capture device traffic (needs elevation on connect)',
                                    trailing: ConnectiveSwitch(
                                      value: _tunNow,
                                      semanticsLabel: 'Enable TUN',
                                      onChanged: () {
                                        final v = !_tunNow;
                                        setState(() => _routingTun = v);
                                        widget.state.onTunChanged?.call(v);
                                      },
                                    ),
                                  ),
                                  SettingRow(
                                    icon: Icons.straighten,
                                    title: 'Interface MTU',
                                    guide: SettingGuide.mtu,
                                    subtitle:
                                        'Lower it if large packets misbehave',
                                    trailing: SizedBox(
                                      width: 96,
                                      child: DarkTextField(
                                        controller: _mtu,
                                        number: true,
                                        keyboardType: TextInputType.number,
                                        opacity: 1,
                                        onChanged: (v) {
                                          _mtuDebounce?.cancel();
                                          _mtuDebounce = Timer(
                                              const Duration(milliseconds: 600),
                                              () {
                                            final n = int.tryParse(v.trim());
                                            if (n != null) {
                                              widget.state.onMtuChanged
                                                  ?.call(n);
                                            }
                                          });
                                        },
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: C.md),
                        // DNS & Kill switch
                        Panel(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const SectionHeading(Icons.dns_outlined, 'DNS',
                                  guide: SettingGuide.dns),
                              const SizedBox(height: 16),
                              InnerGroup(
                                children: [
                                  RadioOption(
                                    icon: Icons.dns_outlined,
                                    title: 'Proxy-aware',
                                    subtitle:
                                        'DNS through the proxy (anti-leak)',
                                    active: _dnsModeNow == 'proxy',
                                    verticalPadding: C.sm,
                                    onTap: () => _setDns('proxy'),
                                  ),
                                  RadioOption(
                                    icon: Icons.laptop_mac,
                                    title: 'System',
                                    subtitle: 'Leave the OS resolver alone',
                                    active: _dnsModeNow == 'system',
                                    verticalPadding: C.sm,
                                    onTap: () => _setDns('system'),
                                  ),
                                  RadioOption(
                                      icon: Icons.tune,
                                      title: 'Custom',
                                      subtitle:
                                          'Use the resolvers in DNS & networking',
                                      active: _dnsModeNow == 'custom',
                                      verticalPadding: C.sm,
                                      onTap: () => _setDns('custom')),
                                ],
                              ),
                              const SizedBox(height: C.sm),
                              const SectionHeading(
                                  Icons.power_settings_new_rounded,
                                  'Kill switch'),
                              const SizedBox(height: 16),
                              InnerGroup(
                                children: [
                                  SettingRow(
                                    icon: Icons.block,
                                    title: 'Kill switch',
                                    guide: SettingGuide.killSwitch,
                                    subtitle:
                                        'Block non-tunnel egress (nftables, needs elevation)',
                                    trailing: ConnectiveSwitch(
                                      value: _killNow,
                                      semanticsLabel: 'Toggle kill switch',
                                      onChanged: () {
                                        final v = !_killNow;
                                        if (v &&
                                            (_splitModeNow != 'off' ||
                                                _routeModeNow ==
                                                    'iran-direct')) {
                                          ScaffoldMessenger.of(context)
                                              .showSnackBar(
                                            const SnackBar(
                                              content: Text(
                                                  'The kill switch conflicts with split tunneling / Iran Direct — turn those off first.'),
                                            ),
                                          );
                                          return;
                                        }
                                        setState(() => _killswitch = v);
                                        widget.state.onKillSwitchChanged
                                            ?.call(v);
                                      },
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
                  const SizedBox(width: C.md),
                  // Split tunneling
                  Expanded(
                    child: Panel(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              const Expanded(
                                  child: SectionHeading(
                                      Icons.call_split_rounded,
                                      'Split tunneling',
                                      guide: SettingGuide.split)),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: C.sm, vertical: 2),
                                decoration: BoxDecoration(
                                  color: context.palette.accent
                                      .withValues(alpha: 0.20),
                                  borderRadius: BorderRadius.circular(C.rSm),
                                  border: Border.all(
                                      color: context.palette.accent
                                          .withValues(alpha: 0.35)),
                                ),
                                child: Text('Per-app rules',
                                    style: T.monoSm(
                                        color: context.palette.accent)),
                              ),
                            ],
                          ),
                          const SizedBox(height: C.md),
                          InnerGroup(
                            children: [
                              RadioOption(
                                icon: Icons.link_off,
                                title: 'Off',
                                subtitle: 'Everything follows the routing mode',
                                active: _splitModeNow == 'off',
                                verticalPadding: C.sm,
                                onTap: () => _setSplit('off'),
                              ),
                              RadioOption(
                                icon: Icons.call_split,
                                title: 'Bypass VPN for these apps',
                                subtitle:
                                    'Listed apps connect directly, rest uses the VPN',
                                active: _splitModeNow == 'bypass',
                                verticalPadding: C.sm,
                                onTap: () => _setSplit('bypass'),
                              ),
                              RadioOption(
                                icon: Icons.filter_alt_outlined,
                                title: 'Only these apps use VPN',
                                subtitle:
                                    'Listed apps use the VPN, rest connects directly',
                                active: _splitModeNow == 'only',
                                verticalPadding: C.sm,
                                onTap: () => _setSplit('only'),
                              ),
                            ],
                          ),
                          const SizedBox(height: C.md),
                          Row(
                            children: [
                              Expanded(
                                  child: DarkTextField(
                                      controller: _addApp,
                                      hint:
                                          'Add app by exe name (e.g. firefox)')),
                              const SizedBox(width: C.sm),
                              PillButton(
                                  label: 'Add',
                                  kind: PillKind.primary,
                                  onPressed: _addAppToList),
                            ],
                          ),
                          const SizedBox(height: C.md),
                          Row(
                            children: [
                              Expanded(
                                child: DarkTextField(
                                  controller: _filter,
                                  hint: 'Filter apps...',
                                  search: true,
                                  keyboardType: TextInputType.text,
                                  onChanged: (v) => setState(
                                      () => _filterQ = v.trim().toLowerCase()),
                                ),
                              ),
                              const SizedBox(width: C.md),
                              HoverBuilder(
                                builder: (context, hovered) => MotionTap(
                                  key: const Key('routing-refresh-apps'),
                                  onTap: _refreshApps,
                                  child: AnimatedContainer(
                                    duration: motionDuration(context),
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: C.md, vertical: 6),
                                    decoration: BoxDecoration(
                                      color: context.palette.surfacePressed
                                          .withValues(alpha: 0.85),
                                      borderRadius:
                                          BorderRadius.circular(C.rDefault),
                                      border: Border.all(
                                          color: hovered
                                              ? context.palette.accent
                                              : context.palette.textPrimary
                                                  .withValues(alpha: 0.15)),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        AnimatedRotation(
                                            turns: hovered &&
                                                    !MediaQuery
                                                        .disableAnimationsOf(
                                                            context)
                                                ? .125
                                                : 0,
                                            duration: motionDuration(
                                                context, C.tabSlide),
                                            curve: C.easeTabSlide,
                                            child: Icon(Icons.refresh,
                                                size: 15,
                                                color: context.palette.accent)),
                                        const SizedBox(width: C.xs),
                                        Text('Refresh',
                                            style: T.labelSm(
                                                color: context.palette.accent)),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: C.md),
                          _appsList(),
                          const SizedBox(height: C.md),
                          Row(
                            children: [
                              Icon(Icons.info_outline,
                                  size: 14,
                                  color: context.palette.textSecondary),
                              const SizedBox(width: C.xs),
                              Expanded(
                                child: Text(
                                  'Routing, TUN, kill-switch and split-tunnel changes apply on the next connect. Per-app rules need TUN enabled.',
                                  style: T.bodySm(
                                      color: context.palette.textSecondary),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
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

  Widget _appsList() {
    final apps = _appsNow;
    final missing = [
      for (final a in apps)
        if (!_identities.containsKey(a.id)) a.id
    ];
    if (missing.isNotEmpty) unawaited(_resolveApps(missing));
    final visible = apps
        .where((a) =>
            _filterQ.isEmpty ||
            a.id.toLowerCase().contains(_filterQ) ||
            _displayName(a).toLowerCase().contains(_filterQ))
        .toList();
    return Container(
      height: 288,
      decoration: BoxDecoration(
        color: context.palette.bg.withValues(alpha: 0.50),
        borderRadius: BorderRadius.circular(C.rDefault),
        border: Border.all(color: context.palette.border),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(C.rDefault),
        child: ScrollbarTheme(
          data: ScrollbarThemeData(
            thumbColor: WidgetStateProperty.resolveWith((states) =>
                states.contains(WidgetState.hovered)
                    ? context.palette.textTertiary
                    : context.palette.border),
            thickness: WidgetStateProperty.all(6),
            radius: const Radius.circular(6),
          ),
          child: Scrollbar(
            controller: _appsScroll,
            child: ListView.builder(
              controller: _appsScroll,
              padding: const EdgeInsets.all(C.sm),
              itemCount: visible.length,
              itemBuilder: (context, index) {
                final app = visible[index];
                return HoverBuilder(
                  key: ValueKey(app.id),
                  builder: (context, hovered) => MotionTap(
                    pressedScale: .985,
                    onTap: () => _toggleApp(app, !app.checked),
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: AnimatedContainer(
                        duration: motionDuration(context),
                        padding: const EdgeInsets.symmetric(
                            horizontal: C.md, vertical: C.sm),
                        decoration: BoxDecoration(
                          color: hovered
                              ? context.palette.surfaceHover
                                  .withValues(alpha: 0.70)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(C.rDefault),
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 16,
                              height: 16,
                              child: Checkbox(
                                value: app.checked,
                                onChanged: (v) => _toggleApp(app, v ?? false),
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                visualDensity: VisualDensity.compact,
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(C.rXs)),
                                side: BorderSide(
                                    color: context.palette.textTertiary),
                                fillColor:
                                    WidgetStateProperty.resolveWith((states) {
                                  if (states.contains(WidgetState.selected)) {
                                    return context.palette.accent;
                                  }
                                  return context.palette.surfaceHover;
                                }),
                                checkColor: context.palette.onAccent,
                              ),
                            ),
                            const SizedBox(width: C.md),
                            AppLogo(_identities[app.id]?.icon, size: 28),
                            const SizedBox(width: C.md),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(_displayName(app),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: T.labelLg(
                                          color: context.palette.textPrimary)),
                                  Tooltip(
                                      message: app.id,
                                      child: Text(app.id,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          textDirection: TextDirection.ltr,
                                          style: T.monoSm(
                                              color: context
                                                  .palette.textSecondary))),
                                ],
                              ),
                            ),
                            const SizedBox(width: C.sm),
                            Text(
                                app.count > 0
                                    ? 'Running ×${app.count}'
                                    : 'Configured',
                                style: T.labelSm(
                                    color: context.palette.textTertiary)),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
