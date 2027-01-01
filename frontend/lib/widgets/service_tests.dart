import 'package:flutter/material.dart';
import '../state/app_store.dart';
import 'app_picker.dart';
import 'server_order.dart';

Future<void> showServiceTests(
    BuildContext context, AppStore store, List<String> ids) async {
  final names = serverChoices(store);
  final targets = {
    for (final id in ids)
      if (names.containsKey(id)) id: names[id]!
  };
  if (targets.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            tr(context, 'Add a server first.', 'ابتدا سرور اضافه کنید.'))));
    return;
  }
  await Navigator.of(context)
      .push(MaterialPageRoute<void>(builder: (_) => _Tests(store, targets)));
}

typedef _Check = ({String name, String url, String marker});
const _presets = [
  (name: 'YouTube', url: 'https://www.youtube.com/', marker: 'ytInitialData'),
  (
    name: 'Telegram',
    url: 'https://telegram.org/',
    marker: 'Telegram Messenger'
  ),
  (
    name: 'Discord',
    url: 'https://discord.com/api/v10/gateway',
    marker: 'wss://gateway.discord.gg'
  ),
  (name: 'GitHub', url: 'https://api.github.com/', marker: 'current_user_url'),
  (name: 'WhatsApp', url: 'https://web.whatsapp.com/', marker: 'WhatsApp Web'),
];

class _Tests extends StatefulWidget {
  const _Tests(this.store, this.targets);
  final AppStore store;
  final Map<String, String> targets;
  @override
  State<_Tests> createState() => _TestsState();
}

class _TestsState extends State<_Tests> {
  AppStore get store => widget.store;
  final url = TextEditingController(), marker = TextEditingController();
  final selected = <_Check>[];
  final hosts = <String>[];
  String? app, error, runId;
  bool busy = false, report = false, matchedOnly = false;
  String t(String en, String fa) => tr(context, en, fa);

  @override
  void dispose() {
    url.dispose();
    marker.dispose();
    super.dispose();
  }

  void toggle(_Check c) {
    setState(() {
      error = null;
      if (selected.remove(c)) return;
      if (selected.length >= 8) {
        error = t('Choose up to 8 checks.', 'حداکثر ۸ مورد انتخاب کنید.');
        return;
      }
      selected.add(c);
    });
  }

  bool addUrl() {
    final text = url.text.trim();
    final u = Uri.tryParse(text.contains('://') ? text : 'https://$text');
    if (u == null ||
        !['https', 'http'].contains(u.scheme) ||
        u.host.isEmpty ||
        u.userInfo.isNotEmpty ||
        u.hasFragment ||
        text.contains(RegExp(r'\s'))) {
      setState(() => error = t('Enter a public URL without credentials or #.',
          'یک نشانی عمومی بدون اطلاعات ورود و # وارد کنید.'));
      return false;
    }
    final c = (name: u.host, url: u.toString(), marker: marker.text.trim());
    if (!selected.contains(c)) toggle(c);
    if (!selected.contains(c)) return false;
    url.clear();
    marker.clear();
    return true;
  }

  Future<void> discover({bool refresh = false}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final next = refresh ? app : await pickApp(context, store);
      if (next == null || !mounted) return;
      app = next;
      hosts.clear();
      final result = await store.client.call('apps.hosts', {'app': next});
      if (!mounted) return;
      hosts.addAll((result as List).whereType<String>());
      if (hosts.isEmpty) {
        error = t(
            'No live HTTPS hosts found. Use the app through Connective, then refresh. Some apps hide hostnames.',
            'میزبان HTTPS فعالی پیدا نشد. برنامه را با اتصال فعال باز و سپس تازه‌سازی کنید. برخی برنامه‌ها نام میزبان را پنهان می‌کنند.');
      }
    } catch (_) {
      if (mounted) {
        error = t('Connect with TUN enabled, open the app and refresh.',
            'با TUN متصل شوید، برنامه را باز و تازه‌سازی کنید.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> run() async {
    if (store.testingServices || busy) return;
    if (url.text.trim().isNotEmpty && !addUrl()) return;
    if (selected.isEmpty) {
      setState(() => error = t(
          'Choose a service or add a URL.', 'یک سرویس یا نشانی انتخاب کنید.'));
      return;
    }
    setState(() {
      report = true;
      error = null;
      matchedOnly = false;
    });
    final start = store.testServices(widget.targets.keys.toList(), [
      for (final c in selected) {'url': c.url, 'marker': c.marker}
    ]);
    final id = runId = store.serviceRun;
    await start;
    if (mounted &&
        id == runId &&
        id == store.serviceRun &&
        store.serviceStartError != null) {
      setState(() {
        error = store.serviceStartError;
        report = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
        onPopInvokedWithResult: (popped, _) {
          if (popped && store.testingServices && store.serviceRun == runId) {
            store.cancelTests();
          }
        },
        child: page(context),
      );

  Widget page(BuildContext context) {
    final theme = Theme.of(context), colors = theme.colorScheme;
    final count = widget.targets.length;
    return Scaffold(
        appBar: AppBar(
            title: Text(
                t('Test apps & websites', 'آزمایش برنامه‌ها و وب‌سایت‌ها'))),
        body: SafeArea(
            child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 830),
                    child: ListenableBuilder(
                        listenable: store,
                        builder: (context, _) {
                          final running = store.testingServices;
                          final results = store.serviceResults;
                          final rows = widget.targets.entries
                              .where((e) =>
                                  !matchedOnly ||
                                  results[e.key]
                                          ?.where(
                                              (r) => r['state'] == 'matched')
                                          .length ==
                                      selected.length)
                              .toList();
                          return ListView.builder(
                              padding:
                                  const EdgeInsets.fromLTRB(20, 12, 20, 32),
                              itemCount: report ? rows.length + 1 : 1,
                              itemBuilder: (context, i) {
                                if (i > 0) {
                                  final e = rows[i - 1];
                                  return resultCard(e.key, e.value);
                                }
                                return Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Container(
                                          padding: const EdgeInsets.all(20),
                                          decoration: BoxDecoration(
                                              color: colors.primaryContainer
                                                  .withValues(alpha: .45),
                                              borderRadius:
                                                  BorderRadius.circular(22)),
                                          child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Icon(
                                                    Icons
                                                        .travel_explore_rounded,
                                                    color: colors.primary,
                                                    size: 32),
                                                const SizedBox(height: 10),
                                                Text(
                                                    count == 1
                                                        ? widget.targets.values
                                                            .first
                                                        : t('Compare $count servers',
                                                            'مقایسه $count سرور'),
                                                    style: theme
                                                        .textTheme.titleLarge),
                                                const SizedBox(height: 6),
                                                Text(t(
                                                    'Each server requests the pages you choose. A match means verified HTTPS and expected text. Sign-in, calls and playback still need an in-app check.',
                                                    'هر سرور صفحه‌های انتخابی را درخواست می‌کند. تطابق یعنی HTTPS معتبر و متن مورد انتظار. ورود، تماس و پخش را در خود برنامه بررسی کنید.')),
                                              ])),
                                      const SizedBox(height: 20),
                                      if (!report) ...[
                                        Text(t('Quick checks', 'آزمایش سریع'),
                                            style: theme.textTheme.titleMedium),
                                        Wrap(spacing: 8, children: [
                                          for (final c in _presets)
                                            FilterChip(
                                                selected: selected.contains(c),
                                                label: Text(c.name),
                                                onSelected: (_) => toggle(c))
                                        ]),
                                        const Divider(height: 28),
                                        OutlinedButton.icon(
                                            onPressed: busy ? null : discover,
                                            icon: const Icon(Icons.apps),
                                            label: Text(t('Choose an app',
                                                'انتخاب برنامه'))),
                                        if (busy &&
                                            ModalRoute.isCurrentOf(context) ==
                                                true)
                                          const LinearProgressIndicator(),
                                        if (app != null) ...[
                                          ListTile(
                                              contentPadding: EdgeInsets.zero,
                                              title: Text(app!),
                                              subtitle: Text(t(
                                                  'Live hostnames only. Choose a host to test its HTTPS homepage.',
                                                  'فقط میزبان‌های فعال؛ برای آزمایش صفحه اول یک میزبان انتخاب کنید.')),
                                              trailing: IconButton(
                                                  onPressed: busy
                                                      ? null
                                                      : () => discover(
                                                          refresh: true),
                                                  icon: const Icon(
                                                      Icons.refresh))),
                                          Wrap(spacing: 6, children: [
                                            for (final host in hosts)
                                              Builder(builder: (_) {
                                                final c = (
                                                  name: host,
                                                  url: 'https://$host/',
                                                  marker: ''
                                                );
                                                return FilterChip(
                                                    selected:
                                                        selected.contains(c),
                                                    label: Text(host),
                                                    onSelected: (_) =>
                                                        toggle(c));
                                              })
                                          ]),
                                        ],
                                        const SizedBox(height: 14),
                                        TextField(
                                            controller: url,
                                            textDirection: TextDirection.ltr,
                                            keyboardType: TextInputType.url,
                                            autocorrect: false,
                                            enableSuggestions: false,
                                            decoration: InputDecoration(
                                                prefixIcon:
                                                    const Icon(Icons.link),
                                                labelText: t(
                                                    'Website or public API URL',
                                                    'نشانی سایت یا API عمومی'),
                                                hintText:
                                                    'https://example.com/status')),
                                        const SizedBox(height: 10),
                                        TextField(
                                            controller: marker,
                                            maxLength: 128,
                                            onSubmitted: (_) => addUrl(),
                                            decoration: InputDecoration(
                                                labelText: t(
                                                    'Expected text (optional)',
                                                    'متن مورد انتظار (اختیاری)'),
                                                counterText: '',
                                                suffixIcon: IconButton(
                                                    tooltip: t('Add URL',
                                                        'افزودن نشانی'),
                                                    onPressed: addUrl,
                                                    icon: const Icon(Icons
                                                        .add_circle_outline)))),
                                        const SizedBox(height: 8),
                                        Text(
                                            t('Use public URLs only. Without expected text, a reply stays unverified.',
                                                'فقط نشانی عمومی وارد کنید. بدون متن مورد انتظار، پاسخ تأیید نمی‌شود.'),
                                            style: theme.textTheme.bodySmall),
                                        if (selected.isNotEmpty)
                                          const Divider(height: 28),
                                        for (final c in selected)
                                          ListTile(
                                              contentPadding: EdgeInsets.zero,
                                              title: Text(c.url,
                                                  textDirection:
                                                      TextDirection.ltr),
                                              subtitle: Text(c.marker.isEmpty
                                                  ? t('Response only',
                                                      'فقط پاسخ')
                                                  : t('Look for “${c.marker}”',
                                                      'جستجوی «${c.marker}»')),
                                              trailing: IconButton(
                                                  icon: const Icon(Icons.close),
                                                  onPressed: () => toggle(c))),
                                        if (error != null)
                                          Padding(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      vertical: 12),
                                              child: Text(error!,
                                                  style: TextStyle(
                                                      color: colors.error))),
                                        const SizedBox(height: 16),
                                        FilledButton.icon(
                                            onPressed: busy ||
                                                    store.testingServers
                                                        .isNotEmpty
                                                ? null
                                                : run,
                                            icon: const Icon(
                                                Icons.play_arrow_rounded),
                                            label: Text(t(
                                                'Run checks', 'شروع آزمایش'))),
                                      ] else ...[
                                        Text(
                                            t('${results.length} of $count servers checked',
                                                '${results.length} از $count سرور آزمایش شد'),
                                            style: theme.textTheme.titleMedium),
                                        const SizedBox(height: 8),
                                        LinearProgressIndicator(
                                            value: results.length / count),
                                        const SizedBox(height: 10),
                                        Wrap(spacing: 10, children: [
                                          if (running)
                                            OutlinedButton.icon(
                                                onPressed: store.cancelTests,
                                                icon: const Icon(Icons.stop),
                                                label: Text(t('Stop', 'توقف')))
                                          else ...[
                                            OutlinedButton(
                                                onPressed: () => setState(
                                                    () => report = false),
                                                child: Text(t('Edit checks',
                                                    'ویرایش آزمایش‌ها'))),
                                            FilledButton(
                                                onPressed: run,
                                                child: Text(t('Run again',
                                                    'آزمایش مجدد')))
                                          ],
                                          if (selected.every(
                                              (c) => c.marker.isNotEmpty))
                                            FilterChip(
                                                selected: matchedOnly,
                                                onSelected: (v) => setState(
                                                    () => matchedOnly = v),
                                                label: Text(t(
                                                    'All checks matched',
                                                    'تطابق همه موارد'))),
                                        ]),
                                        if (rows.isEmpty)
                                          Text(t(
                                              'No servers matched every check.',
                                              'هیچ سروری با تمام آزمایش‌ها مطابقت نداشت.')),
                                        const SizedBox(height: 10),
                                      ],
                                    ]);
                              });
                        })))));
  }

  Widget resultCard(String id, String name) {
    final data = store.serviceResults[id];
    final theme = Theme.of(context);
    return Card(
        child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(children: [
                    Expanded(
                        child: Text(name, style: theme.textTheme.titleMedium)),
                    if (data != null && !store.testingServices)
                      TextButton(
                          onPressed: () async {
                            final ok = await store.selectServer(id);
                            if (!mounted ||
                                ModalRoute.isCurrentOf(context) != true) {
                              return;
                            }
                            if (ok) {
                              Navigator.pop(context);
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                      content: Text(store.lastError ??
                                          t('Could not select server',
                                              'انتخاب سرور ناموفق بود'))));
                            }
                          },
                          child: Text(t('Select', 'انتخاب')))
                  ]),
                  if (data == null)
                    Text(store.testingServices
                        ? t('Waiting…', 'در انتظار…')
                        : t('No result', 'بدون نتیجه'))
                  else
                    for (final (i, r) in data.indexed)
                      if (i < selected.length)
                        Builder(builder: (context) {
                          final state = r['state'];
                          final label = switch (state) {
                            'matched' => t('Text matched', 'تطابق متن'),
                            'response' =>
                              t('Unverified response', 'پاسخ تأییدنشده'),
                            'mismatch' => t('Text missing', 'متن پیدا نشد'),
                            'challenge' => t('Access challenge', 'مانع دسترسی'),
                            'empty' => t('Empty or incomplete', 'خالی یا ناقص'),
                            'timeout' => t('Timed out', 'پایان مهلت'),
                            'certificate' =>
                              t('Certificate error', 'خطای گواهی'),
                            'uplink' =>
                              t('Network unavailable', 'شبکه در دسترس نیست'),
                            'config' => t('Invalid server', 'سرور نامعتبر'),
                            'http' => t('Unverified status', 'وضعیت تأییدنشده'),
                            _ => t('Request failed', 'درخواست ناموفق')
                          };
                          final ok = state == 'matched';
                          return ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                  ok
                                      ? Icons.verified_rounded
                                      : Icons.info_outline,
                                  color: ok
                                      ? Colors.teal
                                      : theme.colorScheme.onSurfaceVariant),
                              title: Text(selected[i].url,
                                  textDirection: TextDirection.ltr),
                              subtitle: Text([
                                label,
                                if (r['status'] != null) 'HTTP ${r['status']}',
                                '${r['ms']} ms'
                              ].join(' · ')));
                        })
                ])));
  }
}
