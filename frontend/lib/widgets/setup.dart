import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../services/backup.dart';
import '../services/clipboard.dart';
import '../services/connective_link.dart';
import '../services/migration.dart';
import '../state/app_store.dart';
import 'qr_scanner.dart';
import 'server_order.dart';

part 'link_page.dart';
part 'migration_page.dart';

Future<bool?> showMigration(BuildContext context, AppStore store) =>
    Navigator.push<bool>(
        context, MaterialPageRoute(builder: (_) => _MigrationPage(store)));

Future<bool?> showLink(BuildContext context, AppStore store,
        {bool receive = false}) =>
    Navigator.push<bool>(
        context, MaterialPageRoute(builder: (_) => _LinkPage(store, receive)));

class SetupGate extends StatefulWidget {
  const SetupGate(
      {super.key,
      required this.store,
      required this.welcome,
      required this.child});
  final AppStore store;
  final bool welcome;
  final Widget child;

  @override
  State<SetupGate> createState() => _SetupGateState();
}

class _SetupGateState extends State<SetupGate> {
  bool finished = false;
  String t(String en, String fa) => tr(context, en, fa);

  Future<void> start(Future<bool?> Function() flow) async {
    if (finished || ModalRoute.isCurrentOf(context) != true) return;
    if (await flow() == true && mounted) setState(() => finished = true);
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.welcome || finished) return widget.child;
    return _SetupLayout(children: [
      _Intro(
          '👋',
          t('Welcome to Connective', 'به کانکتیو خوش آمدید'),
          t('Glad you chose us! Where are your servers now?',
              'خوشحالیم که ما را انتخاب کردید! سرورهایتان کجا هستند؟')),
      _Action(
          Icons.move_to_inbox_outlined,
          t('In another VPN app', 'در یک برنامهٔ دیگر'),
          t('Bring over profiles from v2rayN, Hiddify, Happ, V2Box, Karing and more.',
              'انتقال نمایه‌ها از v2rayN، هیدیفای، Happ، V2Box، کارینگ و سایر برنامه‌ها.'),
          () => start(() => showMigration(context, widget.store))),
      _Action(
          Icons.qr_code_scanner_rounded,
          'Connective Link',
          t('Copy servers from another device with a QR or one-time code.',
              'کپی سرورها از دستگاه دیگر با کد QR یا کد یک‌بارمصرف.'),
          () => start(() => showLink(context, widget.store, receive: true))),
      const SizedBox(height: 12),
      OutlinedButton(
          onPressed: () => setState(() => finished = true),
          child: Text(t('Start fresh', 'شروع بدون انتقال'))),
      const SizedBox(height: 12),
      Text(
          t('You can always import later in Settings → Link devices & import.',
              'بعداً هم می‌توانید از تنظیمات ← اتصال دستگاه‌ها و ورود اطلاعات استفاده کنید.'),
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodySmall),
    ]);
  }
}

class _SetupLayout extends StatelessWidget {
  const _SetupLayout({this.title, required this.children});
  final String? title;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: title == null ? null : AppBar(title: Text(title!)),
      body: DecoratedBox(
        decoration: BoxDecoration(
            gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
              c.primary.withValues(alpha: .08),
              c.surface.withValues(alpha: 0)
            ])),
        child: SafeArea(
            child: Center(
                child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 20, vertical: 24),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 540),
                      child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: children),
                    )))),
      ),
    );
  }
}

class _Intro extends StatelessWidget {
  const _Intro(this.emoji, this.title, this.body);
  final String emoji, title, body;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
        padding: const EdgeInsets.only(bottom: 20),
        child: Column(children: [
          Text(emoji,
              style: const TextStyle(
                  fontFamily: 'Noto Color Emoji', fontSize: 46)),
          const SizedBox(height: 12),
          Text(title,
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineSmall
                  ?.copyWith(fontWeight: FontWeight.bold)),
          const SizedBox(height: 8),
          Text(body,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyLarge
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
        ]));
  }
}

class _Action extends StatelessWidget {
  const _Action(this.icon, this.title, this.detail, this.onTap);
  final IconData icon;
  final String title, detail;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), c = theme.colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      clipBehavior: Clip.antiAlias,
      elevation: 0,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: c.outlineVariant)),
      child: InkWell(
          onTap: onTap,
          child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(children: [
                CircleAvatar(
                    backgroundColor: c.primaryContainer,
                    foregroundColor: c.onPrimaryContainer,
                    child: Icon(icon)),
                const SizedBox(width: 14),
                Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                      Text(title, style: theme.textTheme.titleMedium),
                      if (detail.isNotEmpty)
                        Text(detail,
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(color: c.onSurfaceVariant)),
                    ])),
                const Icon(Icons.chevron_right_rounded),
              ]))),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Text(text,
          textAlign: TextAlign.center,
          style: TextStyle(color: Theme.of(context).colorScheme.error)));
}
