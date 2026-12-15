import 'package:flutter/material.dart';

import '../l10n/labels.dart';
import '../l10n/setting_guides.dart';
import '../theme/connective_theme.dart';

export '../l10n/setting_guides.dart' show SettingGuide;

class GuideLabel extends StatelessWidget {
  final String label;
  final TextStyle style;
  final SettingGuide? guide;
  final bool uppercase;
  const GuideLabel(this.label,
      {super.key, required this.style, this.guide, this.uppercase = false});

  @override
  Widget build(BuildContext context) {
    final title = localized(context, label);
    final text = Text(uppercase ? title.toUpperCase() : title, style: style);
    final topic = guide;
    if (topic == null) return text;
    final fa = Localizations.localeOf(context).languageCode == 'fa';
    final size =
        Theme.of(context).platform == TargetPlatform.android ? 40.0 : 28.0;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Flexible(child: text),
      IconButton(
        tooltip: fa ? 'راهنمای $title' : 'Help with $title',
        style: IconButton.styleFrom(
          minimumSize: Size.square(size),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: ConnectiveTheme.of(context).accent,
        ),
        icon: const Icon(Icons.help_outline_rounded, size: 16),
        onPressed: () => showDialog<void>(
            context: context,
            builder: (_) => _GuideDialog(title, fa ? topic.fa : topic.en)),
      ),
    ]);
  }
}

class _GuideDialog extends StatelessWidget {
  final String title;
  final GuideText guide;
  const _GuideDialog(this.title, this.guide);

  @override
  Widget build(BuildContext context) {
    final t = ConnectiveTheme.of(context);
    final body = t.body.copyWith(fontSize: 14, height: 1.5);
    return Dialog(
      insetPadding: const EdgeInsets.all(16),
      child: SizedBox(
          width: 460,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(20, 10, 8, 6),
                child: Row(children: [
                  Expanded(
                      child: Semantics(
                          header: true, child: Text(title, style: t.title))),
                  const CloseButton(),
                ])),
            Flexible(
                child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(guide.summary, style: body),
                    Container(
                      margin: const EdgeInsets.symmetric(vertical: 16),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                          color: t.accentTint,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: t.accentBorder)),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(children: [
                              Icon(Icons.check_circle_outline,
                                  size: 18, color: t.accent),
                              const SizedBox(width: 6),
                              Expanded(
                                  child: Text(localized(context, 'Recommended'),
                                      style: t.statusTitle
                                          .copyWith(color: t.accent)))
                            ]),
                            const SizedBox(height: 6),
                            Text(guide.recommendation, style: body),
                          ]),
                    ),
                    Text(localized(context, 'Examples'), style: t.statusTitle),
                    for (final example in guide.examples.entries) ...[
                      const SizedBox(height: 12),
                      Text(example.key,
                          style: t.bodyStrong
                              .copyWith(color: t.accent, fontSize: 14)),
                      Text(example.value,
                          style: body.copyWith(color: t.textSecondary)),
                    ],
                  ]),
            )),
          ])),
    );
  }
}
