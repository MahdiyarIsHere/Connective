import 'package:flutter/material.dart';

import '../models/server.dart';
import '../models/subscription.dart';
import '../state/app_store.dart';
import '../theme/connective_theme.dart';
import '../widgets/common.dart';
import '../widgets/honey.dart' show HoneyDialog;
import 'server_row.dart';
import 'undo_delete.dart';
import '../l10n/labels.dart';
import '../widgets/server_order.dart' show tr;

/// Header row shared by the management cards and the Dashboard group
/// card: avatar + name + server count + quota + expiry, with refresh,
/// manage and expand actions.
class SubscriptionHeader extends StatefulWidget {
  final AppStore store;
  final Subscription sub;

  /// When true the parent supplies the card shell (the dashboard's
  /// shared subscription [CGroup]). Otherwise the header paints its own
  /// single group card.
  final bool embedded;

  const SubscriptionHeader(
      {super.key,
      required this.store,
      required this.sub,
      this.embedded = false});

  @override
  State<SubscriptionHeader> createState() => _SubscriptionHeaderState();
}

class _SubscriptionHeaderState extends State<SubscriptionHeader> {
  bool _hover = false;

  AppStore get store => widget.store;
  Subscription get sub => widget.sub;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final t = ConnectiveTheme.of(context);
        final expanded = store.isExpandedSub(sub.id);
        final updating = store.updatingSubs[sub.id] ?? false;
        final count = store.serversOf(sub.id).length;
        final initial = sub.name.trim().isEmpty
            ? '?'
            : sub.name.trim().characters.first.toUpperCase();
        final traffic = sub.traffic;
        final expiry = traffic.expiryLong();
        final expiryPast = traffic.hasExp &&
            traffic.expire != null &&
            traffic.expire!.isBefore(DateTime.now());
        final hasProblem = sub.lastError.isNotEmpty;
        final updateProblem = hasProblem;
        final empty = count == 0;
        final infoColor = updateProblem
            ? t.danger
            : empty
                ? t.warning
                : t.textTertiary;
        final infoTip = updateProblem
            ? 'Update error — see Logs'
            : empty
                ? 'This subscription has no servers'
                : 'Subscription details';

        final content = AnimatedContainer(
          duration: ConnectiveMotion.dur(context, ConnectiveMotion.hover),
          curve: ConnectiveMotion.standard,
          color: _hover ? t.surfaceHover : ConnectiveTheme.transparent,
          constraints: const BoxConstraints(
              minHeight: ConnectiveTheme.subscriptionHeaderMinHeight),
          padding: const EdgeInsets.symmetric(
            horizontal: ConnectiveTheme.s16,
            vertical: ConnectiveTheme.s10,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                width: ConnectiveTheme.s36,
                height: ConnectiveTheme.s36,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: t.neutralChip,
                  borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
                ),
                child: Text(
                  initial,
                  style: t.body.copyWith(
                    fontSize: ConnectiveTheme.fs14,
                    fontWeight: FontWeight.w600,
                    color: t.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: ConnectiveTheme.s12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Directionality(
                            textDirection: TextDirection.ltr,
                            child: Text(
                              sub.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.rowTitle.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: ConnectiveTheme.s8),
                        Text(
                          '$count servers',
                          style: t.caption.copyWith(color: t.textTertiary),
                        ),
                        const SizedBox(width: ConnectiveTheme.s4),
                        Tooltip(
                          message: infoTip,
                          child: Icon(
                            updateProblem
                                ? Icons.error_outline_rounded
                                : Icons.info_outline_rounded,
                            size: ConnectiveTheme.s16,
                            color: infoColor,
                          ),
                        ),
                      ],
                    ),
                    if (traffic.usageShort().isNotEmpty ||
                        (traffic.hasLimit && traffic.total > 0)) ...[
                      const SizedBox(height: ConnectiveTheme.s4),
                      TrafficBar(traffic: traffic),
                    ],
                    if (expiry.isNotEmpty) ...[
                      const SizedBox(height: ConnectiveTheme.s2),
                      Text(
                        expiry,
                        style: t.caption.copyWith(
                          color: expiryPast ? t.danger : t.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: ConnectiveTheme.s8),
              _RefreshButton(
                updating: updating,
                onPressed: () => store.updateSubscriptions(sub.id),
              ),
              CFocusRingScope(
                radius: ConnectiveTheme.rSm,
                child: PopupMenuButton<String>(
                  tooltip: 'Manage subscription',
                  onSelected: (v) => subscriptionMenu(context, store, sub, v),
                  color: t.surface,
                  elevation: 0,
                  shadowColor: ConnectiveTheme.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
                    side: BorderSide(color: t.border),
                  ),
                  position: PopupMenuPosition.under,
                  itemBuilder: (context) => [
                    _menuItem(t, 'test', 'Real delay test'),
                    _menuItem(t, 'download',
                        'Download speed test · ${store.downloadMB} MB per server'),
                    _menuItem(t, 'edit', 'Edit subscription'),
                    _menuItem(t, 'delete', 'Delete subscription'),
                  ],
                  child: Container(
                    width: ConnectiveTheme.s32,
                    height: ConnectiveTheme.s32,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
                      border: Border.all(
                        color: t.border,
                        width: ConnectiveTheme.borderWidth,
                      ),
                    ),
                    child: Icon(
                      Icons.more_horiz_rounded,
                      size: ConnectiveTheme.s18,
                      color: t.textSecondary,
                    ),
                  ),
                ),
              ),
              AnimatedRotation(
                turns: expanded ? 0.25 : 0,
                duration:
                    ConnectiveMotion.dur(context, ConnectiveMotion.chevron),
                curve: ConnectiveMotion.standard,
                child: Icon(
                  Icons.chevron_right_rounded,
                  size: ConnectiveTheme.s18,
                  color: t.textTertiary,
                ),
              ),
            ],
          ),
        );

        final interactive = Opacity(
          opacity: sub.enabled && !empty ? 1 : 0.55,
          child: CFocusRing(
            radius: ConnectiveTheme.rSm,
            enabled: sub.enabled,
            onActivate: () => store.toggleSubscription(sub.id),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _hover = true),
              onExit: (_) => setState(() => _hover = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => store.toggleSubscription(sub.id),
                child: content,
              ),
            ),
          ),
        );

        if (widget.embedded) return interactive;
        return CGroup(children: [interactive]);
      },
    );
  }

  PopupMenuItem<String> _menuItem(
      ConnectiveTheme t, String value, String label) {
    return PopupMenuItem<String>(
      value: value,
      height: ConnectiveTheme.s36,
      child: Text(label, style: t.body),
    );
  }
}

/// Quota summary: usage line above a 4px progress bar. The fill is
/// accent normally, warning above 80% usage, danger above 95%.
class TrafficBar extends StatelessWidget {
  final TrafficInfo traffic;

  const TrafficBar({super.key, required this.traffic});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final usage = traffic.usageShort();
    final hasBar = traffic.hasLimit && traffic.total > 0;
    if (usage.isEmpty && !hasBar) return const SizedBox.shrink();

    final fraction = traffic.usedFraction.clamp(0.0, 1.0);
    final over = fraction > 0.95;
    final fill = over
        ? t.danger
        : fraction > 0.80
            ? t.warning
            : t.accent;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (usage.isNotEmpty)
          Text(
            usage,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: t.caption.copyWith(
              color: over ? t.danger : t.textSecondary,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        if (hasBar) ...[
          const SizedBox(height: ConnectiveTheme.s4),
          SizedBox(
            height: ConnectiveTheme.s4,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(ConnectiveTheme.rPill),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ColoredBox(color: t.border),
                  AnimatedFractionallySizedBox(
                    duration:
                        ConnectiveMotion.dur(context, ConnectiveMotion.slow),
                    curve: ConnectiveMotion.standard,
                    alignment: Alignment.centerLeft,
                    widthFactor: fraction,
                    child: ColoredBox(color: fill),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Collapsible subscription card. Kept for the management surfaces;
/// the dashboard renders the same header inside its shared group card.
class SubscriptionCard extends StatelessWidget {
  final AppStore store;
  final Subscription sub;

  const SubscriptionCard({super.key, required this.store, required this.sub});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final expanded = store.isExpandedSub(sub.id);
        final children = store.serversOf(sub.id);
        return CGroup(children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SubscriptionHeader(store: store, sub: sub, embedded: true),
              AnimatedSize(
                duration:
                    ConnectiveMotion.dur(context, ConnectiveMotion.expand),
                curve: ConnectiveMotion.standard,
                alignment: Alignment.topCenter,
                clipBehavior: Clip.hardEdge,
                child: expanded
                    ? _CardServerList(store: store, servers: children)
                    : const SizedBox(width: double.infinity),
              ),
            ],
          ),
        ]);
      },
    );
  }
}

/// Expanded card body: rows revealed by the parent [AnimatedSize]
/// (160ms) alone. Rows carry their own inset highlight (4px from the
/// card edge), so no extra left padding is added here.
class _CardServerList extends StatelessWidget {
  final AppStore store;
  final List<Server> servers;

  const _CardServerList({required this.store, required this.servers});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final divider = Padding(
      padding: const EdgeInsets.symmetric(horizontal: ConnectiveTheme.s16),
      child: Container(height: ConnectiveTheme.borderWidth, color: t.divider),
    );
    final rows = <Widget>[];
    for (var i = 0; i < servers.length; i++) {
      if (i == 0) rows.add(divider);
      rows.add(ServerRow(
        key: ValueKey(servers[i].id),
        store: store,
        server: servers[i],
      ));
      if (i < servers.length - 1) rows.add(divider);
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: rows,
    );
  }
}

/// Refresh action that spins (800ms/turn, linear) only while an update is
/// running and finishes the current turn before returning to the flat icon.
class _RefreshButton extends StatefulWidget {
  final bool updating;
  final VoidCallback onPressed;

  const _RefreshButton({required this.updating, required this.onPressed});

  @override
  State<_RefreshButton> createState() => _RefreshButtonState();
}

class _RefreshButtonState extends State<_RefreshButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c;
  bool _rotating = false;
  bool _finishing = false;

  bool get _reduced => MediaQuery.maybeOf(context)?.disableAnimations ?? false;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(
      vsync: this,
      duration: ConnectiveMotion.refresh,
    );
    _rotating = widget.updating;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_reduced) {
      _finishing = false;
      _rotating = widget.updating;
      _c.reset();
    } else if (widget.updating && !_c.isAnimating) {
      _c.repeat();
    }
  }

  @override
  void didUpdateWidget(covariant _RefreshButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.updating && !oldWidget.updating) {
      _finishing = false;
      _rotating = true;
      if (!_reduced) _c.repeat();
    } else if (!widget.updating && oldWidget.updating) {
      if (_reduced) {
        _rotating = false;
      } else {
        _finishTurn();
      }
    }
  }

  /// Completes the turn that is already in flight, then stops.
  Future<void> _finishTurn() async {
    _finishing = true;
    final remaining = 1.0 - _c.value;
    if (remaining <= 0.001) {
      _stopNow();
      return;
    }
    await _c.animateTo(
      1,
      duration: ConnectiveMotion.refresh * remaining,
      curve: ConnectiveMotion.linear,
    );
    if (!mounted || !_finishing) return;
    _stopNow();
  }

  void _stopNow() {
    _finishing = false;
    _rotating = false;
    _c.value = 0;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final spinning = widget.updating || _rotating;
    if (!spinning) {
      return CIconButton(
        ghost: true,
        icon: Icons.refresh_rounded,
        tooltip: 'Refresh subscription',
        onPressed: widget.onPressed,
      );
    }
    return SizedBox(
      width: ConnectiveTheme.s32,
      height: ConnectiveTheme.s32,
      child: Center(
        child: RotationTransition(
          turns: _c,
          child: Icon(
            Icons.refresh_rounded,
            size: ConnectiveTheme.s18,
            color: t.textTertiary,
          ),
        ),
      ),
    );
  }
}

Future<void> subscriptionMenu(
    BuildContext context, AppStore store, Subscription sub, String v) async {
  switch (v) {
    case 'download':
      await store
          .testDownload(store.serversOf(sub.id).map((s) => s.id).toList());
      break;
    case 'test':
      await store
          .testServers(store.serversOf(sub.id).map((s) => s.id).toList());
      break;
    case 'edit':
      if (context.mounted) {
        await showSubscriptionDialog(context, store, sub);
      }
      break;
    case 'delete':
      final ok = await showConnectiveDialog<bool>(
            context: context,
            builder: (c) => HoneyDialog(
              title: localized(c, 'Delete subscription?'),
              subtitle: localized(c, 'Every server it brought in goes with it'),
              icon: Icons.delete_outline_rounded,
              width: ConnectiveTheme.dialogWidth,
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(c, false),
                    child: Text(localized(c, 'Cancel'))),
                FilledButton(
                    onPressed: () => Navigator.pop(c, true),
                    style: FilledButton.styleFrom(
                      backgroundColor: ConnectiveTheme.of(c).danger,
                      foregroundColor: ConnectiveTheme.of(c).onAccent,
                    ),
                    child: Text(localized(c, 'Delete'))),
              ],
              child: Text(
                  tr(
                      c,
                      '"${store.private ? '••••' : sub.name}" and its servers will be removed.',
                      'اشتراک «${store.private ? '••••' : sub.name}» و سرورهای آن حذف می‌شوند.'),
                  style: ConnectiveTheme.of(c).body.copyWith(
                      height: ConnectiveTheme.lineHeightRelaxed,
                      color: ConnectiveTheme.of(c).textSecondary)),
            ),
          ) ??
          false;
      if (ok && context.mounted) {
        await removeWithUndo(context, store, sub.id, subscription: true);
      }
      break;
  }
}

/// Add/edit subscription dialog.
Future<void> showSubscriptionDialog(
    BuildContext context, AppStore store, Subscription? existing) async {
  final isNew = existing == null;
  var enabled = existing?.enabled ?? true;
  var saving = false;
  String? errorText;
  String? urlError;
  await showConnectiveDialog<void>(
    context: context,
    builder: (c) => DialogFields(
      initial: [
        existing?.name ?? '',
        existing?.url ?? '',
        existing?.userAgent ?? '',
        '${existing?.updateIntervalMin ?? 0}'
      ],
      builder: (c, setState, fields) {
        final [name, url, agent, interval] = fields;
        final t = ConnectiveTheme.of(c);
        final fieldsFilled =
            name.text.trim().isNotEmpty && url.text.trim().isNotEmpty;

        bool validUrl(String value) {
          // Accept http(s) with a real host: https is the normal case, and
          // http is still valid for local/self-hosted sources.
          final parsed = Uri.tryParse(value);
          if (parsed == null || parsed.host.isEmpty) return false;
          return parsed.scheme == 'https' || parsed.scheme == 'http';
        }

        Future<void> save() async {
          if (saving) return;
          // Read the controllers at call time rather than trusting the
          // captured build state: a click can arrive in the same frame as the
          // final keystroke, before the button has rebuilt as enabled.
          final newName = name.text.trim();
          final newUrl = url.text.trim();
          if (newName.isEmpty || newUrl.isEmpty) return;
          final minutes = int.tryParse(interval.text.trim());
          if (minutes == null || minutes < 0 || minutes > 525600) {
            setState(() => errorText = tr(c, 'Use 0–525600 minutes.',
                'عدد بین ۰ تا ۵۲۵۶۰۰ دقیقه وارد کنید.'));
            return;
          }
          if (!validUrl(newUrl)) {
            setState(() {
              urlError = 'Enter a valid URL starting with https://';
            });
            return;
          }
          setState(() {
            saving = true;
            errorText = null;
            urlError = null;
          });
          final failure = isNew
              ? await store.tryAddSubscription(newName, newUrl,
                  userAgent: agent.text.trim(),
                  updateIntervalMin: minutes,
                  enabled: enabled)
              : await store.tryEditSubscription(existing.id,
                  userAgent: agent.text.trim(),
                  updateIntervalMin: minutes,
                  name: newName,
                  url: newUrl,
                  enabled: enabled);
          if (!c.mounted || ModalRoute.of(c)?.isCurrent != true) return;
          if (failure == null) {
            Navigator.pop(c);
          } else {
            setState(() {
              saving = false;
              errorText = failure;
            });
          }
        }

        return Dialog(
          backgroundColor: ConnectiveTheme.transparent,
          elevation: 0,
          insetPadding: const EdgeInsets.all(ConnectiveTheme.s24),
          child: ConstrainedBox(
            constraints:
                const BoxConstraints(maxWidth: ConnectiveTheme.dialogMaxWidth),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: t.surface,
                borderRadius: BorderRadius.circular(ConnectiveTheme.rXl),
                border: Border.all(
                    color: t.border, width: ConnectiveTheme.borderWidth),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(ConnectiveTheme.rXl),
                child: SingleChildScrollView(
                    child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        ConnectiveTheme.s20,
                        ConnectiveTheme.s20,
                        ConnectiveTheme.s20,
                        ConnectiveTheme.s12,
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: ConnectiveTheme.s32,
                            height: ConnectiveTheme.s32,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: t.surfaceHover,
                              borderRadius:
                                  BorderRadius.circular(ConnectiveTheme.rMd),
                            ),
                            child: Icon(
                              Icons.cloud_download_outlined,
                              size: ConnectiveTheme.s18,
                              color: t.textSecondary,
                            ),
                          ),
                          const SizedBox(width: ConnectiveTheme.s12),
                          Expanded(
                            child: Text(
                              localized(
                                  c,
                                  isNew
                                      ? 'Add subscription'
                                      : 'Edit subscription'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: t.body.copyWith(
                                fontSize: ConnectiveTheme.fs16,
                                fontWeight: FontWeight.w600,
                                color: t.textPrimary,
                              ),
                            ),
                          ),
                          CIconButton(
                            icon: Icons.close_rounded,
                            tooltip: localized(c, 'Close'),
                            onPressed: () => Navigator.pop(c),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: ConnectiveTheme.s20,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          CField(
                            label: localized(c, 'Name'),
                            inputLabel: localized(c, 'Name'),
                            controller: name,
                            hint: localized(c, 'e.g. Germany Servers'),
                            onChanged: (_) => setState(() {}),
                          ),
                          const SizedBox(height: ConnectiveTheme.s16),
                          CField(
                            label: localized(c, 'Subscription URL'),
                            inputLabel:
                                localized(c, 'Subscription URL (https://…)'),
                            controller: url,
                            hint: 'https://…',
                            keyboardType: TextInputType.url,
                            errorText: urlError,
                            onChanged: (_) => setState(() => urlError = null),
                          ),
                          const SizedBox(height: ConnectiveTheme.s16),
                          TextField(
                              controller: interval,
                              keyboardType: TextInputType.number,
                              decoration: InputDecoration(
                                  labelText: tr(c, 'Refresh interval (minutes)',
                                      'فاصله به‌روزرسانی (دقیقه)'),
                                  helperText: tr(
                                      c,
                                      '0 uses the 24-hour default',
                                      '۰ یعنی مقدار پیش‌فرض ۲۴ ساعت'))),
                          const SizedBox(height: ConnectiveTheme.s16),
                          TextField(
                              controller: agent,
                              maxLength: 256,
                              decoration: InputDecoration(
                                  labelText: 'User-Agent',
                                  hintText: tr(c, 'Default', 'پیش‌فرض'))),
                          const SizedBox(height: ConnectiveTheme.s16),
                          Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(localized(c, 'Enabled'),
                                        style: t.rowTitle),
                                    const SizedBox(height: ConnectiveTheme.s2),
                                    Text(
                                      localized(c,
                                          'Disabled subscriptions are skipped on update'),
                                      style: t.caption.copyWith(
                                        color: t.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: ConnectiveTheme.s12),
                              CSwitch(
                                value: enabled,
                                onChanged: (v) => setState(() => enabled = v),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (errorText != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(
                          ConnectiveTheme.s20,
                          ConnectiveTheme.s12,
                          ConnectiveTheme.s20,
                          0,
                        ),
                        child: Row(children: [
                          Expanded(
                              child: Text(
                            errorText!,
                            key: const Key('subscription-dialog-error'),
                            style: t.caption.copyWith(color: t.danger),
                          )),
                          CloseButton(
                              onPressed: () =>
                                  setState(() => errorText = null)),
                        ]),
                      ),
                    Container(
                      margin: const EdgeInsets.only(top: ConnectiveTheme.s16),
                      padding: const EdgeInsets.symmetric(
                        horizontal: ConnectiveTheme.s20,
                        vertical: ConnectiveTheme.s16,
                      ),
                      decoration: BoxDecoration(
                        border: Border(
                          top: BorderSide(
                              color: t.divider,
                              width: ConnectiveTheme.borderWidth),
                        ),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          CButton(
                            label: localized(c, 'Cancel'),
                            variant: CButtonVariant.text,
                            onPressed: () => Navigator.pop(c),
                          ),
                          const SizedBox(width: ConnectiveTheme.s8),
                          _DialogSaveButton(
                            visuallyEnabled: fieldsFilled,
                            saving: saving,
                            onSave: save,
                          ),
                        ],
                      ),
                    ),
                  ],
                )),
              ),
            ),
          ),
        );
      },
    ),
  );
}

/// Primary Save control for the subscription dialog.
///
/// Rendered as a real [FilledButton] so it keeps the platform dialog
/// semantics (and the `FilledButton`/Save automation contract), but styled
/// entirely from theme tokens to match the flat [CButton] primary variant:
/// no elevation, no ink splash, 45% opacity while disabled, and an inline
/// spinner while saving.
class _DialogSaveButton extends StatefulWidget {
  final bool visuallyEnabled;
  final bool saving;
  final VoidCallback onSave;

  const _DialogSaveButton({
    required this.visuallyEnabled,
    required this.saving,
    required this.onSave,
  });

  @override
  State<_DialogSaveButton> createState() => _DialogSaveButtonState();
}

class _DialogSaveButtonState extends State<_DialogSaveButton> {
  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Opacity(
      opacity: widget.visuallyEnabled ? 1 : 0.45,
      child: FilledButton(
        // Kept tappable while the form is incomplete so a click that lands in
        // the same frame as the last keystroke still reaches the controller
        // re-check in the dialog's save handler.
        onPressed: widget.saving ? null : widget.onSave,
        style: ButtonStyle(
          animationDuration:
              ConnectiveMotion.dur(context, ConnectiveMotion.fast),
          splashFactory: NoSplash.splashFactory,
          enableFeedback: false,
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) return t.accentPressed;
            if (states.contains(WidgetState.hovered)) return t.accentHover;
            return t.accent;
          }),
          foregroundColor: WidgetStateProperty.all(t.onAccent),
          overlayColor: WidgetStateProperty.all(ConnectiveTheme.transparent),
          elevation: WidgetStateProperty.all(0),
          shadowColor: WidgetStateProperty.all(ConnectiveTheme.transparent),
          padding: WidgetStateProperty.all(
            const EdgeInsets.symmetric(horizontal: ConnectiveTheme.s14),
          ),
          minimumSize: WidgetStateProperty.all(const Size(0, 36)),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: WidgetStateProperty.all(
            RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
              side: const BorderSide(
                  color: ConnectiveTheme.transparent,
                  width: ConnectiveTheme.borderWidth),
            ),
          ),
          textStyle: WidgetStateProperty.all(t.buttonText),
        ),
        child: AnimatedSwitcher(
          duration: ConnectiveMotion.dur(context, ConnectiveMotion.fast),
          child: widget.saving
              ? SizedBox(
                  key: const ValueKey('save-loading'),
                  width: ConnectiveTheme.s14,
                  height: ConnectiveTheme.s14,
                  child: CircularProgressIndicator(
                    strokeWidth: ConnectiveTheme.strokeHairline,
                    color: t.onAccent,
                  ),
                )
              : const Text('Save', key: ValueKey('save-label')),
        ),
      ),
    );
  }
}
