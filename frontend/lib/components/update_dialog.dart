import 'package:flutter/material.dart';

import '../models/update.dart';
import '../state/app_store.dart';
import '../theme/connective_theme.dart';
import '../widgets/common.dart';
import '../widgets/dismissible_notice.dart';
import '../widgets/honey.dart';
import 'update_progress.dart';

/// Update details + action dialog (§13, §36): current → new version,
/// release notes, size, then state-driven actions. Everything reflects
/// backend state; the dialog never simulates progress.
Future<void> showUpdateDialog(BuildContext context, AppStore store) {
  return showConnectiveDialog<void>(
    context: context,
    builder: (c) => ListenableBuilder(
      listenable: store,
      builder: (context, _) => HoneyDialog(
        key: const Key('update-dialog'),
        title: store.updateInfo == null
            ? 'Software update'
            : 'Connective ${store.updateInfo!.version}',
        subtitle: store.updateInfo == null
            ? 'Checking for a new build'
            : 'A newer build is ready when you are',
        icon: Icons.system_update_alt_rounded,
        actions: _actions(context, store),
        child: _Body(store: store),
      ),
    ),
  );
}

class _Body extends StatelessWidget {
  final AppStore store;

  const _Body({required this.store});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final info = store.updateInfo;
    final state = store.updateState;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (info != null) ...[
          Container(
            padding: const EdgeInsets.fromLTRB(ConnectiveTheme.s13, ConnectiveTheme.s11, ConnectiveTheme.s13, ConnectiveTheme.s11),
            decoration: BoxDecoration(
              color: t.surfaceHover,
              borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
              border: Border.all(color: t.border),
            ),
            child: Row(
              children: [
                Expanded(
                  child: _Version(
                    label: 'Current:',
                    value:
                        store.updateCurrent.isEmpty ? '?' : store.updateCurrent,
                    muted: true,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: ConnectiveTheme.s10),
                  child: Icon(Icons.arrow_forward_rounded,
                      size: 15, color: t.textTertiary),
                ),
                Expanded(
                  child: _Version(
                    label: 'New:',
                    value: info.version,
                    muted: false,
                  ),
                ),
              ],
            ),
          ),
          if (info.releaseNotes.isNotEmpty) ...[
            const SizedBox(height: ConnectiveTheme.s14),
            Text("What's new:",
                style: t.caption.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: ConnectiveTheme.s7),
            for (final n in info.releaseNotes)
              Padding(
                padding: const EdgeInsets.only(bottom: ConnectiveTheme.s5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: 4,
                      height: 4,
                      margin: const EdgeInsets.only(top: ConnectiveTheme.s6),
                      decoration: BoxDecoration(
                          color: t.textTertiary, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: ConnectiveTheme.s8),
                    Expanded(
                        child: Text(n,
                            style: t.caption
                                .copyWith(color: t.textSecondary))),
                  ],
                ),
              ),
          ],
          const SizedBox(height: ConnectiveTheme.s8),
          Row(
            children: [
              Icon(Icons.inventory_2_outlined,
                  size: 13, color: t.textTertiary),
              const SizedBox(width: ConnectiveTheme.s6),
              Text(
                'Download: ${info.sizeLabel} · ${info.artifactType}',
                style: t.caption.copyWith(color: t.textTertiary),
              ),
            ],
          ),
          const SizedBox(height: ConnectiveTheme.s14),
        ],
        if (store.updateBusy)
          UpdateProgressBar(state: state, progress: store.updateProgress),
        if (state == UpdateStates.updated)
          _Notice(
            color: t.success,
            icon: Icons.check_circle_outline_rounded,
            text:
                'Connective is now running ${info?.version ?? 'the new version'}.',
          ),
        if (state == UpdateStates.restarting)
          _Notice(
            color: t.warning,
            icon: Icons.restart_alt_rounded,
            text:
                'The new version is ready. Close Connective to finish installing — your VPN disconnects — then start it again from the menu.',
          ),
        if (state == UpdateStates.failed && store.updateError != null)
          _Notice(
            color: t.danger,
            icon: Icons.error_outline_rounded,
            text: store.updateError!,
          ),
        if (state == UpdateStates.rolledBack)
          _Notice(
            color: t.warning,
            icon: Icons.restore_rounded,
            text:
                'The new version failed its health check and the previous version was restored.',
          ),
      ],
    );
  }
}

class _Version extends StatelessWidget {
  final String label;
  final String value;
  final bool muted;

  const _Version(
      {required this.label, required this.value, required this.muted});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label,
            style: t.caption.copyWith(
                fontWeight: FontWeight.w500, color: t.textTertiary)),
        const SizedBox(height: ConnectiveTheme.s2),
        Text(value,
            overflow: TextOverflow.ellipsis,
            style: t.body.copyWith(
                fontSize: ConnectiveTheme.fs14,
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: muted ? t.textSecondary : t.textPrimary)),
      ],
    );
  }
}

class _Notice extends StatelessWidget {
  final Color color;
  final IconData icon;
  final String text;

  const _Notice({required this.color, required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    return DismissibleNotice(
        key: ValueKey(text),
        builder: (close) => Container(
              width: double.infinity,
              padding: const EdgeInsets.all(ConnectiveTheme.s12),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(ConnectiveTheme.rSm),
                border: Border.all(color: color.withValues(alpha: 0.22)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(icon, color: color, size: 17),
                  const SizedBox(width: ConnectiveTheme.s9),
                  Expanded(
                    child: Text(text,
                        style: t.body.copyWith(
                            fontSize: ConnectiveTheme.fs12, height: 1.45)),
                  ),
                  close,
                ],
              ),
            ));
  }
}

List<Widget> _actions(BuildContext context, AppStore store) {
  final state = store.updateState;
  void pop() => Navigator.of(context).maybePop();
  Widget later(String label) => TextButton(
        key: const Key('update-dialog-later'),
        onPressed: pop,
        child: Text(label),
      );
  if (state == UpdateStates.restarting) {
    // Restarting is "busy" but Cancel cannot recall a spawned
    // installer — the only honest actions are restart or wait.
    return [
      later('Not now'),
      FilledButton(
        key: const Key('update-dialog-restart'),
        onPressed: () {
          pop();
          store.restartForUpdate();
        },
        child: const Text('Restart now'),
      ),
    ];
  }
  if (store.updateBusy) {
    return [
      TextButton(
        key: const Key('update-dialog-cancel'),
        onPressed: () => store.cancelUpdate(),
        child: const Text('Cancel'),
      ),
    ];
  }
  switch (state) {
    case UpdateStates.available:
      if (store.updateStaged) {
        return [
          later('Later'),
          FilledButton(
            key: const Key('update-dialog-install'),
            onPressed: () => store.installUpdate(),
            child: const Text('Install now'),
          ),
        ];
      }
      return [
        later('Later'),
        FilledButton(
          key: const Key('update-dialog-download'),
          onPressed: () => store.downloadUpdate(),
          child: const Text('Update now'),
        ),
      ];
    case UpdateStates.updated:
      return [
        TextButton(
          key: const Key('update-dialog-close'),
          onPressed: pop,
          child: const Text('Close'),
        ),
      ];
    case UpdateStates.failed:
    case UpdateStates.rolledBack:
    case UpdateStates.cancelled:
      // Retry re-checks (the only legal transition out of these
      // states) and resumes the download automatically.
      return [
        TextButton(
          key: const Key('update-dialog-close'),
          onPressed: pop,
          child: const Text('Close'),
        ),
        FilledButton(
          key: const Key('update-dialog-retry'),
          onPressed: () => store.retryUpdate(),
          child: const Text('Try again'),
        ),
      ];
    default:
      return [later('Close')];
  }
}
