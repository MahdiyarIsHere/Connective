import 'package:flutter/material.dart';

import '../l10n/labels.dart';
import '../state/insights.dart';
import '../theme/app_accent.dart';
import '../theme/connective_theme.dart';
import 'connection_robot.dart';

Future<void> editAppearance(BuildContext context, Insights preferences,
        {bool mobile = false}) =>
    showDialog<void>(
        context: context,
        builder: (_) => _AppearanceEditor(preferences, mobile));

class _AppearanceEditor extends StatefulWidget {
  const _AppearanceEditor(this.preferences, this.mobile);
  final Insights preferences;
  final bool mobile;
  @override
  State<_AppearanceEditor> createState() => _AppearanceEditorState();
}

class _AppearanceEditorState extends State<_AppearanceEditor> {
  late AppAccent accent = AppAccent.fromKey(widget.preferences.value('accent'));
  late String dial = widget.preferences.dial;
  late String spacing = widget.preferences.value('serverSpacing', 'standard');
  late bool reduceMotion = widget.preferences.flag('reduceMotion');
  late bool hideTraffic = widget.preferences.flag('hideTraffic');

  void _reset() => setState(() {
        accent = AppAccent.blue;
        dial = 'robot';
        spacing = 'standard';
        reduceMotion = false;
        hideTraffic = false;
      });

  void _save() {
    widget.preferences.saveAppearance(
        accent: accent.key,
        dial: dial,
        spacing: spacing,
        reduceMotion: reduceMotion,
        hideTraffic: hideTraffic);
    Navigator.pop(context);
  }

  String label(String text) => localized(context, text);

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final brightness = Theme.of(context).brightness;
    final color = accent.color(brightness);
    Widget choices(
            String value, List<String> names, ValueChanged<String> select) =>
        Wrap(spacing: 8, children: [
          for (final name in names)
            ChoiceChip(
                label: Text(label(name)),
                selected: value == name.toLowerCase(),
                selectedColor: color.withValues(alpha: .18),
                onSelected: (_) => setState(() => select(name.toLowerCase())))
        ]);
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      child: SizedBox(
          width: 460,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(label('Dashboard appearance'), style: t.title),
                  const SizedBox(height: 14),
                  Flexible(
                      child: SingleChildScrollView(
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                        _preview(t, color),
                        const SizedBox(height: 18),
                        Text(label('Accent color'), style: t.statusTitle),
                        const SizedBox(height: 6),
                        Wrap(spacing: 6, runSpacing: 4, children: [
                          for (final option in AppAccent.values)
                            Semantics(
                                selected: option == accent,
                                child: IconButton(
                                  tooltip: label(option.name),
                                  onPressed: () =>
                                      setState(() => accent = option),
                                  padding: const EdgeInsets.all(4),
                                  icon: Container(
                                      width: 32,
                                      height: 32,
                                      decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: option.color(brightness)),
                                      child: option == accent
                                          ? Icon(Icons.check_rounded,
                                              color: t.onAccent, size: 21)
                                          : null),
                                )),
                        ]),
                        const SizedBox(height: 14),
                        Text(label('Connection button'), style: t.statusTitle),
                        choices(dial, ['Robot', 'Power', 'Shield'],
                            (v) => dial = v),
                        const SizedBox(height: 14),
                        Text(label('Server spacing'), style: t.statusTitle),
                        choices(spacing, ['Compact', 'Standard', 'Roomy'],
                            (v) => spacing = v),
                        if (widget.mobile)
                          SwitchListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(label('Show traffic and time'),
                                  style: t.bodyStrong),
                              value: !hideTraffic,
                              onChanged: (v) =>
                                  setState(() => hideTraffic = !v)),
                        SwitchListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(label('Reduce motion'),
                                style: t.bodyStrong),
                            value: reduceMotion,
                            onChanged: (v) => setState(() => reduceMotion = v)),
                      ]))),
                  const Divider(),
                  OverflowBar(
                      alignment: MainAxisAlignment.end,
                      spacing: 6,
                      children: [
                        TextButton(
                            onPressed: _reset, child: Text(label('Reset'))),
                        TextButton(
                            onPressed: () => Navigator.pop(context),
                            child: Text(label('Cancel'))),
                        FilledButton(
                            onPressed: _save,
                            style: FilledButton.styleFrom(
                                backgroundColor: color,
                                foregroundColor: t.onAccent),
                            child: Text(label('Save'))),
                      ]),
                ]),
          )),
    );
  }

  Widget _preview(ConnectiveTheme t, Color color) {
    final gap =
        switch (spacing) { 'compact' => 3.0, 'roomy' => 10.0, _ => 6.0 };
    return ExcludeSemantics(
        child: Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: t.bg,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: t.border)),
      child: Row(children: [
        Container(
            width: 76,
            height: 76,
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xff10223c),
                border: Border.all(color: accent.dark, width: 2)),
            child: dial == 'robot'
                ? MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                        disableAnimations: reduceMotion ||
                            MediaQuery.disableAnimationsOf(context)),
                    child: const ConnectionRobot(pose: RobotPose.connected))
                : Icon(dialIcon(dial), size: 40, color: accent.dark)),
        const SizedBox(width: 18),
        Expanded(
            child: Column(children: [
          for (final index in [1, 2])
            Container(
                padding: EdgeInsets.symmetric(vertical: gap, horizontal: 8),
                decoration: BoxDecoration(
                    color: index == 1 ? color.withValues(alpha: .14) : null,
                    borderRadius: BorderRadius.circular(7)),
                child: Row(children: [
                  Icon(Icons.dns_outlined,
                      size: 16, color: index == 1 ? color : t.textSecondary),
                  const SizedBox(width: 6),
                  Expanded(
                      child: Text('${label('Server')} $index',
                          style: t.bodyStrong,
                          overflow: TextOverflow.ellipsis)),
                  if (index == 1) Icon(Icons.check, size: 16, color: color)
                ])),
          if (widget.mobile && !hideTraffic)
            Text('↓ 2 MB/s    ↑ 24 KB/s', style: t.caption),
        ])),
      ]),
    ));
  }
}

IconData dialIcon(String dial) =>
    dial == 'shield' ? Icons.shield_outlined : Icons.power_settings_new_rounded;
