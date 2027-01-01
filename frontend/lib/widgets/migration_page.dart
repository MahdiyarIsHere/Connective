part of 'setup.dart';

class _MigrationPage extends StatefulWidget {
  const _MigrationPage(this.store);
  final AppStore store;
  @override
  State<_MigrationPage> createState() => _MigrationPageState();
}

class _MigrationPageState extends State<_MigrationPage> {
  String t(String en, String fa) => tr(context, en, fa);
  SourceApp? source;
  Migration? preview;
  String? error, progress, summary;
  bool importing = false, includeLinks = true, saved = false;
  bool stopAfterCurrent = false;
  final chosen = <String>{};
  String label(SourceApp app) =>
      app == SourceApp.other ? t('Another app', 'برنامه‌ای دیگر') : app.label;

  Future<void> read(Future<Migration?> Function() load,
      {bool discovery = false}) async {
    if (progress != null) return;
    setState(() {
      progress = t('Looking for profiles…', 'در جستجوی نمایه‌ها…');
      error = null;
    });
    try {
      final result = await load();
      if (!mounted || result == null) return;
      if (result.empty) {
        if (!discovery) {
          error = t(
              'No supported links found. Try a plain text export or copy the share links.',
              'لینک پشتیبانی‌شده‌ای پیدا نشد. خروجی متنی یا لینک اشتراک‌گذاری را امتحان کنید.');
        }
        return;
      }
      preview = result;
      includeLinks = result.links.isNotEmpty;
      chosen
        ..clear()
        ..addAll(result.subscriptions);
    } catch (_) {
      if (mounted) {
        error = t('Could not read this export. Try copying links instead.',
            'خواندن فایل ممکن نشد. کپی لینک‌ها را امتحان کنید.');
      }
    } finally {
      if (mounted) setState(() => progress = null);
    }
  }

  void choose(SourceApp app) {
    if (source != null) return;
    setState(() => source = app);
    if (!Platform.isAndroid && app != SourceApp.other) {
      read(() => Migration.discover(app), discovery: true);
    }
  }

  Future<void> openFile() => read(() async {
        final file = (await FilePicker.platform.pickFiles())?.files.single;
        if (file == null) return null;
        if (file.path == null) throw const FormatException();
        return Migration.readFile(file.path!);
      });

  Future<void> paste() => read(() async {
        final data = await Clipboard.getData(Clipboard.kTextPlain);
        return Migration()..parse(data?.text ?? '');
      });

  Future<void> save() async {
    if (importing || summary != null || preview == null) return;
    final store = widget.store, data = preview!;
    final subscriptions = chosen.toList();
    setState(() {
      importing = true;
      progress = t('Importing servers…', 'در حال افزودن سرورها…');
    });
    var added = 0,
        subs = 0,
        failed = 0,
        duplicates = 0,
        refreshErrors = 0,
        skipped = 0;
    try {
      if (includeLinks) {
        final result = await store.importServers(data.links.join('\n'));
        added = result?.added ?? 0;
        duplicates = result?.duplicates ?? 0;
        failed = result?.invalid ?? data.links.length;
      }
      for (final (i, url) in subscriptions.indexed) {
        if (!mounted) return;
        if (stopAfterCurrent) {
          skipped = subscriptions.length - i;
          break;
        }
        if (store.subscriptions.any((s) => s.url == url)) {
          duplicates++;
          continue;
        }
        setState(() => progress = t(
            'Fetching subscription ${i + 1} of ${subscriptions.length}…',
            'دریافت اشتراک ${i + 1} از ${subscriptions.length}…'));
        final err = await store.tryAddSubscription(Uri.parse(url).host, url);
        // Android can save the profile even when the first fetch fails.
        // Read back the stored list before deciding how to report it.
        if (err != null) await store.refreshSubs();
        final record =
            store.subscriptions.where((s) => s.url == url).firstOrNull;
        if (record != null) {
          subs++;
          if (err != null || record.lastError.isNotEmpty) refreshErrors++;
        } else {
          failed++;
        }
      }
    } catch (_) {
      failed++;
    }
    if (!mounted) return;
    setState(() {
      importing = false;
      saved = added + subs > 0;
      progress = null;
      summary = [
        t('Added: $added manual ${added == 1 ? 'server' : 'servers'} and $subs ${subs == 1 ? 'subscription' : 'subscriptions'}.',
            '$added سرور دستی و $subs اشتراک اضافه شد.'),
        if (duplicates > 0)
          t('$duplicates already saved.',
              '$duplicates مورد از قبل ذخیره شده بود.'),
        if (failed > 0)
          t('$failed could not be imported.', 'ورود $failed مورد ممکن نشد.'),
        if (skipped > 0)
          t('Subscriptions skipped: $skipped.', '$skipped اشتراک رد شد.'),
        if (refreshErrors > 0)
          t('Subscriptions that need a refresh: $refreshErrors. Check your network and update from the dashboard.',
              'برای $refreshErrors اشتراک، شبکه را بررسی کنید و از صفحه اصلی به‌روزرسانی کنید.'),
        if (saved)
          t('Choose a server on the dashboard to connect.',
              'برای اتصال یک سرور در صفحه اصلی انتخاب کنید.'),
      ].join('\n');
    });
  }

  void reset() => setState(() {
        source = null;
        stopAfterCurrent = false;
        error = null;
        preview = null;
        summary = null;
        chosen.clear();
      });

  @override
  Widget build(BuildContext context) {
    final data = preview;
    final name = source == null ? '' : label(source!);
    final other = source == SourceApp.other;
    return PopScope(
        canPop: !importing,
        child: _SetupLayout(
            title: t('Import profiles', 'ورود نمایه‌ها'),
            children: [
              if (progress != null) ...[
                _Intro('📂', name, progress!),
                const LinearProgressIndicator(),
                if (importing && chosen.isNotEmpty)
                  TextButton(
                      onPressed: stopAfterCurrent
                          ? null
                          : () => setState(() => stopAfterCurrent = true),
                      child: Text(stopAfterCurrent
                          ? t('Finishing current import…',
                              'در حال تکمیل مورد فعلی…')
                          : t('Stop after this item', 'توقف پس از این مورد'))),
              ] else if (summary != null) ...[
                _Intro(
                    saved ? '🎉' : '📋',
                    saved
                        ? t('Profiles saved', 'نمایه‌ها ذخیره شدند')
                        : t('Nothing added', 'چیزی اضافه نشد'),
                    summary!),
                FilledButton(
                    onPressed: () => Navigator.pop(context, saved),
                    child: Text(t('Done', 'تمام'))),
                if (!saved)
                  TextButton(
                      onPressed: reset,
                      child:
                          Text(t('Try another export', 'امتحان خروجی دیگر'))),
              ] else if (data != null) ...[
                _Intro(
                    '📋',
                    t('Review your import', 'بررسی پیش از ورود'),
                    t('$name • Only import sources you trust. Selected subscriptions will be fetched when you confirm.',
                        '$name • فقط منابع قابل اعتماد را انتخاب کنید. پس از تأیید اشتراک‌ها دریافت می‌شوند.')),
                if (data.links.isNotEmpty)
                  CheckboxListTile(
                      value: includeLinks,
                      onChanged: (v) => setState(() => includeLinks = v!),
                      title: Text(t('${data.links.length} server links',
                          '${data.links.length} لینک سرور')),
                      subtitle: Text(t(
                          'Invalid and duplicate links will be skipped.',
                          'لینک‌های تکراری و نامعتبر رد می‌شوند.'))),
                for (final (i, url) in data.subscriptions.indexed)
                  CheckboxListTile(
                      value: chosen.contains(url),
                      onChanged: (v) => setState(() {
                            if (v!) {
                              chosen.add(url);
                            } else {
                              chosen.remove(url);
                            }
                          }),
                      title: Text(
                          widget.store.private
                              ? '•••• ${i + 1}'
                              : Uri.parse(url).origin,
                          textDirection: TextDirection.ltr),
                      subtitle:
                          Text(t('Subscription ${i + 1}', 'اشتراک ${i + 1}'))),
                if (data.skipped > 0)
                  _Notice(t('${data.skipped} unsupported entries skipped.',
                      '${data.skipped} مورد پشتیبانی نشد.')),
                const SizedBox(height: 16),
                FilledButton(
                    onPressed: includeLinks || chosen.isNotEmpty ? save : null,
                    child: Text(t('Import selected', 'ورود موارد انتخابی'))),
                TextButton(
                    onPressed: reset,
                    child: Text(t('Change source', 'تغییر منبع'))),
              ] else if (source == null) ...[
                _Intro(
                    '📦',
                    t('Which app do you use?',
                        'از کدام برنامه استفاده می‌کنید؟'),
                    Platform.isAndroid
                        ? t('Android keeps apps separate. Copy share links or export your profiles in the old app first.',
                            'اندروید داده‌های برنامه‌ها را جدا نگه می‌دارد. ابتدا لینک‌ها را کپی کنید یا از نمایه‌ها خروجی بگیرید.')
                        : t('We’ll look in the selected app’s usual folders on this device. You’ll review everything before import.',
                            'پوشه‌های معمول برنامه انتخابی را در این دستگاه بررسی می‌کنیم. پیش از ورود می‌توانید موارد را ببینید.')),
                for (final app in SourceApp.values)
                  _Action(
                      app == SourceApp.other
                          ? Icons.file_open_outlined
                          : Icons.apps_rounded,
                      label(app),
                      '',
                      () => choose(app)),
              ] else ...[
                _Intro(
                    '📤',
                    name,
                    [
                      if (!Platform.isAndroid && !other)
                        t('No readable profiles found in the usual folders.',
                            'نمایه‌ای در پوشه‌های معمول پیدا نشد.'),
                      t('Open the app, choose Share or Export, then copy server links or the subscription URL. Return here to paste or pick a file.',
                          'در برنامه گزینه اشتراک‌گذاری یا خروجی را بزنید و لینک سرورها یا آدرس اشتراک را کپی کنید. اینجا بچسبانید یا فایل را انتخاب کنید.'),
                    ].join(' ')),
                _Action(
                    Icons.content_paste_rounded,
                    t('Paste links', 'چسباندن لینک‌ها'),
                    t('One server or subscription per line',
                        'هر سرور یا اشتراک در یک خط'),
                    paste),
                _Action(
                    Icons.folder_open_rounded,
                    t('Open export', 'باز کردن خروجی'),
                    Platform.isAndroid
                        ? 'TXT • JSON • Base64'
                        : 'TXT • JSON • Base64 • SQLite',
                    openFile),
                if (error != null) _Notice(error!),
                TextButton(
                    onPressed: reset,
                    child: Text(t('Choose another app', 'انتخاب برنامه دیگر'))),
              ],
            ]));
  }
}
