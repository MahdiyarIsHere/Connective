import 'dart:async';

import 'package:flutter/material.dart';

import '../state.dart';
import '../theme.dart';
import '../widgets/common.dart';

class _App {
  final String name;
  final String subtitle;
  bool checked;
  final String id;
  _App(this.name, this.subtitle, this.checked, {this.id = ''});
}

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

  final List<_App> _apps = [
    _App('chromium-browser', 'Running ×13 · chromium-browser', true),
    _App('firefox-bin', 'Running ×13 · firefox-bin', false),
    _App('ai.opencode', 'Running ×8 · ai.opencode', false),
    _App('bwrap', 'Running ×7 · bwrap', false),
    _App('cohesion', 'Running ×7 · cohesion', false),
    _App('gdbus', 'Running ×7 · gdbus', false),
    _App('bash', 'Running ×6 · bash', false),
  ];

  // Live values (adapter) win over demo-local state when present.
  String get _routeModeNow => widget.state.liveRoutingMode ?? _routeMode;
  String get _dnsModeNow => widget.state.liveDnsMode ?? _dnsMode;
  String get _splitModeNow => widget.state.liveSplitMode ?? _splitMode;
  bool get _tunNow => widget.state.liveTun ?? _routingTun;
  bool get _killNow => widget.state.liveKillSwitch ?? _killswitch;

  List<_App> get _appsNow {
    final live = widget.state.liveApps;
    if (live == null) return _apps;
    return [
      for (final a in live) _App(a.name, a.subtitle, a.checked, id: a.id),
    ];
  }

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

  void _toggleApp(_App app, bool v) {
    if (app.id.isNotEmpty && widget.state.onAppToggled != null) {
      widget.state.onAppToggled!(app.id, v);
    } else {
      setState(() => app.checked = v);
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
      _apps.insert(0, _App(val, 'Custom rule · $val', true));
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
                                  Icons.alt_route_rounded, 'Routing mode'),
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
                              const SectionHeading(Icons.dns_outlined, 'DNS'),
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
                              const SectionHeading(
                                  Icons.call_split_rounded, 'Split tunneling'),
                              const Spacer(),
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
                                  onTap: () =>
                                      widget.state.onRefreshApps?.call(),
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
    final visible = _appsNow
        .where(
            (a) => _filterQ.isEmpty || a.name.toLowerCase().contains(_filterQ))
        .toList();
    return Container(
      constraints: const BoxConstraints(maxHeight: 288),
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
            child: SingleChildScrollView(
              controller: _appsScroll,
              padding: const EdgeInsets.all(C.sm),
              child: Column(
                children: [
                  for (final app in visible)
                    HoverBuilder(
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
                                    onChanged: (v) =>
                                        _toggleApp(app, v ?? false),
                                    materialTapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    visualDensity: VisualDensity.compact,
                                    shape: RoundedRectangleBorder(
                                        borderRadius:
                                            BorderRadius.circular(C.rXs)),
                                    side: BorderSide(
                                        color: context.palette.textTertiary),
                                    fillColor: WidgetStateProperty.resolveWith(
                                        (states) {
                                      if (states
                                          .contains(WidgetState.selected)) {
                                        return context.palette.accent;
                                      }
                                      return context.palette.surfaceHover;
                                    }),
                                    checkColor: context.palette.onAccent,
                                  ),
                                ),
                                const SizedBox(width: C.md),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(app.name,
                                          style: T.monoMd(
                                              color:
                                                  context.palette.textPrimary)),
                                      Text(app.subtitle,
                                          style: T.monoSm(
                                              color: context
                                                  .palette.textSecondary)),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
