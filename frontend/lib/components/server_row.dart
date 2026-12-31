import 'package:flutter/material.dart';
import 'undo_delete.dart';

import '../models/connection_state.dart';
import '../models/server.dart';
import '../state/app_store.dart';
import '../utils/country.dart';
import '../theme/connective_theme.dart';
import '../widgets/common.dart';
import '../widgets/honey.dart' show HoneyDialog;
import 'server_dialogs.dart';

/// One server row: [radio] [flag asset] [name] ... [latency] [health
/// dot] [favorite on hover] [chevron]. The flag is the bundled PNG
/// asset (identical pixels on every OS — Windows drops regional-
/// indicator emoji glyphs entirely); the leading flag emoji is
/// stripped from the text so it never renders twice. Expanding
/// reveals details/actions.
class ServerRow extends StatefulWidget {
  final AppStore store;
  final Server server;
  final String? subscriptionName;

  const ServerRow(
      {super.key,
      required this.store,
      required this.server,
      this.subscriptionName});

  @override
  State<ServerRow> createState() => _ServerRowState();
}

class _ServerRowState extends State<ServerRow> {
  bool _hover = false;

  AppStore get store => widget.store;
  Server get server => widget.server;

  static const double _rowHeight = 52;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final t = ConnectiveTheme.of(context);
        final expanded = store.isExpandedServer(server.id);
        final testing = store.testingServers.contains(server.id);
        final isActive = store.activeServerId == server.id &&
            ConnectionStates.isConnected(store.connectionState);
        final isSelected = store.selectedServerId == server.id;

        // Subscription quota/expiry entries look like servers in the
        // stored list but are not places: muted, non-selectable rows.
        if (server.isInfoEntry) return _InfoRow(server: server);

        // Selected (or currently connected): inset accentTint box,
        // 4px from the card edge, 10px radius, 1px accent border.
        // Green is reserved for health, never for selection.
        final highlighted = isSelected || isActive;
        final background = highlighted
            ? t.accentTint
            : _hover
                ? t.surfaceHover
                : ConnectiveTheme.transparent;
        final showStar = _hover || server.favorite;

        return CFocusRing(
          radius: ConnectiveTheme.rMd,
          onActivate: () => store.toggleServer(server.id),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => store.toggleServer(server.id),
              child: AnimatedContainer(
                duration:
                    ConnectiveMotion.dur(context, ConnectiveMotion.selection),
                curve: ConnectiveMotion.standard,
                margin: highlighted
                    ? const EdgeInsets.all(ConnectiveTheme.s4)
                    : EdgeInsets.zero,
                decoration: BoxDecoration(
                  color: background,
                  borderRadius: highlighted
                      ? BorderRadius.circular(ConnectiveTheme.rMd)
                      : BorderRadius.zero,
                  border: Border.all(
                    color: highlighted
                        ? t.accentBorder
                        : ConnectiveTheme.transparent,
                    width: ConnectiveTheme.borderWidth,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: _rowHeight),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: ConnectiveTheme.s16,
                          vertical: ConnectiveTheme.s6,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            _SelectionRadio(
                              selected: isSelected,
                              onTap: () => store.selectServer(server.id),
                            ),
                            const SizedBox(width: ConnectiveTheme.s8),
                            CountryFlag(
                              code: countryCodeOf(
                                country: server.country,
                                displayName: server.rawName,
                              ),
                            ),
                            const SizedBox(width: ConnectiveTheme.s8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  // Stored name with the leading flag
                                  // emoji swapped for the asset above
                                  // (⭐/♾️ markers stay verbatim).
                                  ServerNameText(
                                    stripLeadingFlag(server.rawName),
                                    style: t.rowTitle.copyWith(
                                      color: t.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: ConnectiveTheme.s2),
                                  Text(
                                    _subline(server, widget.subscriptionName),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: t.caption.copyWith(
                                      color: t.textTertiary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: ConnectiveTheme.s8),
                            _Latency(
                              server: server,
                              testing: testing,
                            ),
                            const SizedBox(width: ConnectiveTheme.s8),
                            _HealthDot(health: server.health),
                            const SizedBox(width: ConnectiveTheme.s4),
                            // Favorite lives in the right cluster and
                            // appears on hover (or stays when favorited);
                            // its 32px slot is always reserved so rows
                            // never shift.
                            AnimatedOpacity(
                              opacity: showStar ? 1 : 0,
                              duration: ConnectiveMotion.dur(
                                  context, ConnectiveMotion.hover),
                              curve: ConnectiveMotion.standard,
                              child: IgnorePointer(
                                ignoring: !showStar,
                                child: CIconButton(
                                  icon: server.favorite
                                      ? Icons.star_rounded
                                      : Icons.star_border_rounded,
                                  tooltip: server.favorite
                                      ? 'Remove from favorites'
                                      : 'Mark as favorite',
                                  iconColor: server.favorite
                                      ? t.favorite
                                      : t.textTertiary,
                                  onPressed: () =>
                                      store.toggleFavorite(server.id),
                                ),
                              ),
                            ),
                            AnimatedRotation(
                              turns: expanded ? 0.5 : 0,
                              duration: ConnectiveMotion.dur(
                                  context, ConnectiveMotion.chevron),
                              curve: ConnectiveMotion.standard,
                              child: Icon(
                                Icons.expand_more_rounded,
                                size: ConnectiveTheme.s18,
                                color: t.textTertiary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    AnimatedSize(
                      duration: ConnectiveMotion.dur(
                          context, ConnectiveMotion.expand),
                      curve: ConnectiveMotion.standard,
                      alignment: Alignment.topCenter,
                      child: expanded
                          ? _detail(context,
                              isSelected: isSelected, isActive: isActive)
                          : const SizedBox.shrink(),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  static String _subline(Server s, String? subName) {
    final parts = <String>[s.compactInfo];
    if (subName != null && subName.isNotEmpty) parts.add(subName);
    return parts.join('  ·  ');
  }

  Widget _detail(BuildContext context,
      {required bool isSelected, required bool isActive}) {
    final t = ConnectiveTheme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        ConnectiveTheme.s16,
        ConnectiveTheme.s0,
        ConnectiveTheme.s16,
        ConnectiveTheme.s12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Divider(height: ConnectiveTheme.borderWidth, color: t.divider),
          const SizedBox(height: ConnectiveTheme.s8),
          for (final row in server.detailRows())
            Padding(
              padding: const EdgeInsets.symmetric(vertical: ConnectiveTheme.s2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: ConnectiveTheme.detailLabelWidth,
                    child: Text(
                      row.key,
                      style: t.caption.copyWith(color: t.textTertiary),
                    ),
                  ),
                  Expanded(
                    child: SelectableText(
                      row.value,
                      style: t.caption.copyWith(color: t.textSecondary),
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: ConnectiveTheme.s8),
          Wrap(
            spacing: ConnectiveTheme.s8,
            runSpacing: ConnectiveTheme.s8,
            children: [
              CButton(
                label: isActive
                    ? 'Reconnect'
                    : ConnectionStates.isConnected(store.connectionState)
                        ? 'Switch'
                        : 'Connect',
                icon: Icons.bolt_rounded,
                variant: CButtonVariant.primary,
                onPressed: () => store.connectToServer(server.id),
              ),
              CButton(
                label: isSelected ? 'Selected' : 'Select',
                icon: Icons.check_rounded,
                variant: isSelected
                    ? CButtonVariant.secondary
                    : CButtonVariant.secondary,
                onPressed:
                    isSelected ? null : () => store.selectServer(server.id),
              ),
              CButton(
                label: 'Real delay test',
                icon: Icons.speed_rounded,
                onPressed: () => store.testServers([server.id]),
              ),
              CButton(
                label: 'Download speed test · ${store.downloadMB} MB',
                icon: Icons.download_rounded,
                onPressed: () => store.testDownload([server.id]),
              ),
              CButton(
                label: 'Edit',
                icon: Icons.edit_outlined,
                onPressed: () => showServerEditor(context, store, server),
              ),
              CFocusRingScope(
                radius: ConnectiveTheme.rSm,
                child: PopupMenuButton<String>(
                  tooltip: 'More actions',
                  onSelected: (v) => _action(context, v),
                  color: t.surface,
                  elevation: 0,
                  shadowColor: ConnectiveTheme.transparent,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
                    side: BorderSide(color: t.border),
                  ),
                  icon: Icon(Icons.more_horiz_rounded,
                      size: ConnectiveTheme.s18, color: t.textSecondary),
                  itemBuilder: (context) => [
                    _menuItem(t, 'duplicate', 'Duplicate'),
                    _menuItem(t, 'export', 'Copy share link'),
                    _menuItem(t, 'delete', 'Delete'),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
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

  Future<void> _action(BuildContext context, String v) async {
    final t = ConnectiveTheme.of(context);
    switch (v) {
      case 'duplicate':
        await store.duplicateServer(server.id);
        break;
      case 'export':
        final link = await store.exportServer(server.id);
        if (link != null && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Share link ready (${link.length} chars)')),
          );
        }
        break;
      case 'delete':
        final ok = await showConnectiveDialog<bool>(
              context: context,
              builder: (c) => HoneyDialog(
                title: 'Delete server?',
                subtitle: 'This removes it from your saved endpoints',
                icon: Icons.delete_outline_rounded,
                width: ConnectiveTheme.dialogWidth,
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(c, false),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: () => Navigator.pop(c, true),
                      style: FilledButton.styleFrom(
                        backgroundColor: t.danger,
                        foregroundColor: t.onAccent,
                      ),
                      child: const Text('Delete')),
                ],
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('"', style: t.body.copyWith(color: t.textSecondary)),
                    Flexible(
                      child: ServerNameText(
                        server.rawName,
                        style: t.body.copyWith(color: t.textSecondary),
                      ),
                    ),
                    Text('" will be removed.',
                        style: t.body.copyWith(color: t.textSecondary)),
                  ],
                ),
              ),
            ) ??
            false;
        if (ok && context.mounted) {
          await removeWithUndo(context, store, server.id);
        }
        break;
    }
  }
}

class _SelectionRadio extends StatelessWidget {
  final bool selected;
  final VoidCallback onTap;

  const _SelectionRadio({required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Tooltip(
      message: selected ? 'Selected for connection' : 'Select for connection',
      child: CFocusRing(
        radius: ConnectiveTheme.rPill,
        onActivate: onTap,
        child: Semantics(
          button: true,
          selected: selected,
          label: selected ? 'Selected for connection' : 'Select for connection',
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: SizedBox(
              width: ConnectiveTheme.radioSize,
              height: ConnectiveTheme.radioSize,
              child: AnimatedContainer(
                duration:
                    ConnectiveMotion.dur(context, ConnectiveMotion.selection),
                curve: ConnectiveMotion.standard,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: selected ? t.accent : t.switchOff,
                    width: ConnectiveTheme.strokeHairline,
                  ),
                ),
                alignment: Alignment.center,
                child: AnimatedOpacity(
                  opacity: selected ? 1 : 0,
                  duration:
                      ConnectiveMotion.dur(context, ConnectiveMotion.radio),
                  curve: ConnectiveMotion.standard,
                  child: Container(
                    width: ConnectiveTheme.radioDot,
                    height: ConnectiveTheme.radioDot,
                    decoration: BoxDecoration(
                      color: t.accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Muted, non-selectable row for subscription info entries ("25 Days -
/// 17.77GB"): no radio, no star, no status dot, smaller secondary text.
/// Visually distinct from real servers at a glance.
class _InfoRow extends StatelessWidget {
  final Server server;

  const _InfoRow({required this.server});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: ConnectiveTheme.s16,
        vertical: ConnectiveTheme.s8,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(
            Icons.info_outline_rounded,
            size: ConnectiveTheme.s14,
            color: t.textTertiary,
          ),
          const SizedBox(width: ConnectiveTheme.s8),
          Expanded(
            child: ServerNameText(
              server.rawName,
              style: t.caption.copyWith(color: t.textSecondary),
            ),
          ),
        ],
      ),
    );
  }
}

class _Latency extends StatelessWidget {
  final Server server;
  final bool testing;

  const _Latency({required this.server, required this.testing});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    if (testing) {
      return SizedBox(
        width: ConnectiveTheme.latencyWidth,
        child: Align(
          alignment: Alignment.centerRight,
          child: SizedBox(
            width: ConnectiveTheme.s12,
            height: ConnectiveTheme.s12,
            child: CircularProgressIndicator(
              strokeWidth: ConnectiveTheme.strokeHairline,
              color: t.textTertiary,
            ),
          ),
        ),
      );
    }
    // Offline and untested are identical: "n/a" in textTertiary.
    final unavailable = server.health == 'unhealthy' || server.latencyMs < 0;
    final text = unavailable ? 'n/a' : server.latencyLabel;
    final color =
        unavailable ? t.textTertiary : _latencyColor(t, server.latencyMs);
    return Tooltip(
      message: server.latencyMs < 0
          ? 'Not tested yet'
          : 'Latency: ${server.latencyMs} ms',
      child: SizedBox(
        width: ConnectiveTheme.latencyWidth,
        child: Text(
          text,
          textAlign: TextAlign.right,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: t.caption.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
            color: color,
          ),
        ),
      ),
    );
  }

  static Color _latencyColor(ConnectiveTheme t, int ms) {
    if (ms < 150) return t.success;
    if (ms <= 300) return t.warning;
    return t.danger;
  }
}

/// 8px health dot coloured by state; the word is the tooltip only.
class _HealthDot extends StatelessWidget {
  final String health;

  const _HealthDot({required this.health});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final Color tone;
    final String label;
    switch (health) {
      case 'healthy':
        tone = t.success;
        label = 'Healthy';
        break;
      case 'degraded':
        tone = t.warning;
        label = 'Degraded';
        break;
      case 'unhealthy':
        tone = t.danger;
        label = 'Offline';
        break;
      default:
        tone = t.textTertiary;
        label = 'Unknown';
        break;
    }
    return Tooltip(
      message: label,
      child: CStatusDot(color: tone),
    );
  }
}

/// Tiny uppercase label used next to latency (selected marker).
/// Kept for API compatibility; renders as flat text, not a pill.
class StatusDot extends StatelessWidget {
  final Color color;
  final String label;

  const StatusDot({super.key, required this.color, required this.label});

  @override
  Widget build(BuildContext context) {
    return Text(label,
        style: TextStyle(
            color: color,
            fontSize: ConnectiveTheme.fs11,
            fontWeight: FontWeight.w500));
  }
}
