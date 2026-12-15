import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import '../l10n/labels.dart';
import '../services/backup.dart';
import '../services/diagnostics.dart';
import '../state/app_store.dart';
import '../widgets/server_order.dart';
import '../widgets/appearance_editor.dart';
import '../widgets/guide_label.dart';

void openTools(BuildContext context, AppStore store) => Navigator.push(
    context, MaterialPageRoute(builder: (_) => ToolsPage(store)));

class ToolsPage extends StatefulWidget {
  const ToolsPage(this.store, {super.key});
  final AppStore store;
  @override
  State<ToolsPage> createState() => _ToolsState();
}

class _ToolsState extends State<ToolsPage> with WidgetsBindingObserver {
  AppStore get store => widget.store;
  final domain = TextEditingController();
  String app = '', period = '7', group = 'day';
  bool busy = false, checking = false;
  final _autoConnect = <String, bool>{}, _blockDownload = <String, bool>{};
  Map<String, String> results = {};
  String t(String en, String fa) => tr(context, en, fa);
  static const actions = MethodChannel('connective/actions');
  Map<String, bool>? battery;
  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) {
      WidgetsBinding.instance.addObserver(this);
      loadBattery();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) loadBattery();
  }

  Future<void> loadBattery() async {
    try {
      final result =
          await actions.invokeMapMethod<String, bool>('batteryStatus');
      if (mounted) setState(() => battery = result);
    } on PlatformException {
      return;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    domain.dispose();
    super.dispose();
  }

  void message(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  String date(int ms) {
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final f = MaterialLocalizations.of(context);
    return '${f.formatMediumDate(dt)} ${f.formatTimeOfDay(TimeOfDay.fromDateTime(dt), alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context))}';
  }

  String bytes(int n) => n >= 1000000000
      ? '${(n / 1e9).toStringAsFixed(2)} GB'
      : '${(n / 1e6).toStringAsFixed(2)} MB';
  Future<void> runChecks() async {
    setState(() => checking = true);
    try {
      final report = await diagnose(store);
      if (mounted) setState(() => results = report);
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  Future<void> change(List<String> rules) async {
    await store.updateSettings(store.settings.copyWith(domainRules: rules));
    if (store.lastError != null) {
      message(store.lastError!);
    } else if (mounted) {
      setState(domain.clear);
    }
  }

  Future<void> backup(bool export) async {
    setState(() => busy = true);
    bool restoring = false;
    try {
      final file =
          export ? null : (await FilePicker.platform.pickFiles())?.files.single;
      if (!export && (file == null || file.path == null)) return;
      if (file != null && file.size > 32 * 1024 * 1024) {
        message(t('File too large', 'حجم فایل بیش از حد مجاز است'));
        return;
      }
      if (!mounted) return;
      String pass = '', again = '';
      final accept = await showDialog<bool>(
          context: context,
          builder: (context) => StatefulBuilder(
              builder: (context, set) => AlertDialog(
                      title: Text(export
                          ? t('Encrypt backup', 'رمزگذاری پشتیبان')
                          : t('Unlock backup', 'باز کردن پشتیبان')),
                      content:
                          Column(mainAxisSize: MainAxisSize.min, children: [
                        TextField(
                            autofocus: true,
                            obscureText: true,
                            onChanged: (v) => set(() => pass = v),
                            decoration: InputDecoration(
                                labelText: t('Password', 'گذرواژه'),
                                helperText: export
                                    ? t('12+ characters', 'حداقل ۱۲ نویسه')
                                    : null)),
                        if (export)
                          TextField(
                              obscureText: true,
                              onChanged: (v) => set(() => again = v),
                              decoration: InputDecoration(
                                  labelText:
                                      t('Confirm password', 'تکرار گذرواژه')))
                      ]),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(context),
                            child: Text(MaterialLocalizations.of(context)
                                .cancelButtonLabel)),
                        FilledButton(
                            onPressed: pass.isEmpty ||
                                    export &&
                                        (pass.length < 12 || again != pass)
                                ? null
                                : () => Navigator.pop(context, true),
                            child: Text(t('Continue', 'ادامه')))
                      ])));
      if (accept != true) return;
      if (export) {
        if (await Backup.export(store, pass) && mounted) {
          message(t('Backup saved', 'پشتیبان ذخیره شد'));
        }
        return;
      }
      final doc =
          await Backup.open(await File(file!.path!).readAsBytes(), pass);
      if (!mounted) return;
      final replace = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
                  title: Text(t('Restore preview', 'پیش‌نمایش بازیابی')),
                  scrollable: true,
                  content: Text(
                      "${doc['subscriptions'].length} ${t('subscriptions', 'اشتراک')} · ${doc['servers'].length} ${t('servers', 'سرور')}\n\n${t('Records are validated and restored together offline. Merge keeps existing records. Replace removes records outside this backup. Both apply saved routing and appearance. App lists transfer only on the same operating system.', 'موارد بدون نیاز به اینترنت بررسی و یکجا بازیابی می‌شوند. ادغام موارد فعلی را نگه می‌دارد. جایگزینی موارد خارج از پشتیبان را حذف می‌کند. هر دو روش مسیریابی و ظاهر ذخیره‌شده را اعمال می‌کنند. فهرست برنامه‌ها فقط در سیستم‌عامل یکسان منتقل می‌شود.')}"),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(context),
                        child: Text(MaterialLocalizations.of(context)
                            .cancelButtonLabel)),
                    TextButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: Text(t('Replace', 'جایگزینی'))),
                    FilledButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: Text(t('Merge', 'ادغام')))
                  ]));
      if (replace == null) return;
      restoring = true;
      await Backup.restore(store, doc, replace: replace);
      if (mounted) message(t('Backup restored', 'پشتیبان بازیابی شد'));
    } catch (_) {
      if (mounted) {
        message(restoring
            ? t('Restore could not be confirmed. Refresh the list before retrying.',
                'بازیابی تأیید نشد. پیش از تلاش دوباره فهرست را تازه کنید.')
            : export
                ? t('Could not save backup.', 'ذخیره پشتیبان ناموفق بود.')
                : t('Cannot open backup. Check the file and password.',
                    'فایل و گذرواژه را بررسی کنید.'));
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget section(IconData icon, String title, List<Widget> children,
          {bool expanded = false, SettingGuide? guide}) =>
      Card(
          clipBehavior: Clip.antiAlias,
          child: ExpansionTile(
              maintainState: true,
              initiallyExpanded: expanded,
              leading: Icon(icon),
              title: guide == null
                  ? Text(title)
                  : GuideLabel(title,
                      guide: guide,
                      style: Theme.of(context).textTheme.titleMedium!),
              childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
              children: children));
  Widget toggle(String key, String title) => SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(title),
      value: store.insights.flag(key),
      onChanged: (v) => store.insights.set(key, v));
  Widget history() {
    final h = store.insights;
    final now = DateTime.now();
    final cutoff =
        DateTime(now.year, now.month, now.day - int.parse(period) + 1)
            .millisecondsSinceEpoch;
    final totals = <String, List<int>>{};
    int up = 0, down = 0, duration = 0, sessions = 0;
    for (final row in h.group('traffic').values) {
      if (row['at'] < cutoff) continue;
      final sum = totals.putIfAbsent(row[group], () => [0, 0, 0]);
      sum[0] += row['down'] as int;
      sum[1] += row['up'] as int;
      sum[2] += row['duration'] as int;
      down += row['down'] as int;
      up += row['up'] as int;
      duration += row['duration'] as int;
      sessions += row['sessions'] as int;
    }
    final keys = totals.keys.toList()
      ..sort((a, b) => group == 'day'
          ? b.compareTo(a)
          : totals[b]![2].compareTo(totals[a]![2]));
    String name(String k) => group == 'day'
        ? MaterialLocalizations.of(context).formatMediumDate(DateTime.parse(k))
        : store.private
            ? '••••'
            : group == 'server'
                ? store.servers
                        .where((s) => s.id == k)
                        .firstOrNull
                        ?.displayName ??
                    t('Previous server', 'سرور پیشین')
                : store.subscriptions
                        .where((s) => s.id == k)
                        .firstOrNull
                        ?.name ??
                    t('Manual / previous', 'دستی یا پیشین');
    return section(Icons.bar_chart, t('Traffic history', 'تاریخچه مصرف'), [
      Wrap(spacing: 8, children: [
        for (final p in ['1', '7', '30'])
          ChoiceChip(
              label: Text('$p ${t('d', 'روز')}'),
              selected: period == p,
              onSelected: (_) => setState(() => period = p))
      ]),
      Text(
          '↓ ${bytes(down)}    ↑ ${bytes(up)}    ·    ${duration ~/ 60000} ${t('min', 'دقیقه')}'),
      if (sessions > 0)
        Text(t('$sessions sessions · ${duration ~/ sessions ~/ 1000}s average',
            '$sessions نشست · میانگین ${duration ~/ sessions ~/ 1000} ثانیه')),
      Wrap(spacing: 8, children: [
        for (final k in ['day', 'server', 'sub'])
          ChoiceChip(
              label: Text({
                'day': t('Day', 'روز'),
                'server': t('Server', 'سرور'),
                'sub': t('Subscription', 'اشتراک')
              }[k]!),
              selected: group == k,
              onSelected: (_) => setState(() => group = k))
      ]),
      for (final k in keys)
        ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(name(k)),
            subtitle: Text(
                '↓ ${bytes(totals[k]![0])}    ↑ ${bytes(totals[k]![1])}   ·   ${totals[k]![2] ~/ 60000} ${t('min', 'دقیقه')}')),
      if (keys.isEmpty)
        Text(t('No traffic recorded in this period.',
            'در این بازه مصرفی ثبت نشده است.')),
      Text(t('Local history retention', 'مدت نگهداری محلی')),
      Wrap(spacing: 8, children: [
        for (final d in [1, 7, 30, 90])
          ChoiceChip(
              label: Text('$d ${t('d', 'روز')}'),
              selected: h.days == d,
              onSelected: (_) => h.set('days', d))
      ]),
      TextButton(
          onPressed: h.clear,
          child: Text(
              t('Clear history and scores', 'پاک کردن تاریخچه و امتیازها'))),
    ]);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
      appBar: AppBar(title: Text(t('Tools & insights', 'ابزارها و آمار'))),
      body: SafeArea(
          child: ListenableBuilder(
              listenable: store,
              builder: (context, _) {
                final h = store.insights,
                    s = store.settings,
                    a = store.activeSettings;
                final profiles = h.group('profiles');
                final apps = {
                  for (final a in store.runningApps) a.id: a.displayName,
                  for (final id in s.splitApps) id: id
                };
                final server = store.activeServer ?? store.selectedServer;
                return Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 760),
                        child: ListView(
                            padding: const EdgeInsets.all(14),
                            children: [
                              section(
                                  Icons.monitor_heart_outlined,
                                  t('Connection health', 'سلامت اتصال'),
                                  [
                                    Text(
                                        '${localized(context, store.connectionState)} · ${server?.compactInfo ?? '—'}'),
                                    Text(
                                        '${a.tunEnabled ? 'TUN' : 'Proxy only'} · ${a.routingMode} · ${a.dnsMode} DNS · ${a.splitMode} (${a.splitApps.length})'),
                                    if (store.routingPendingReconnect)
                                      TextButton(
                                          onPressed: store.reconnectToApply,
                                          child: Text(t(
                                              'Saved ${s.routingMode} · Reconnect to apply',
                                              '${s.routingMode} ذخیره شد · اتصال مجدد برای اعمال'))),
                                    if (h.lastSuccess != null)
                                      Text(
                                          '${t('Last connected', 'آخرین اتصال')} ${date(h.lastSuccess!)}'),
                                    if (h.value('lastPath').isNotEmpty &&
                                        h.value('lastPath') !=
                                            store.pathSummary)
                                      Text(
                                          '${t('Last successful path', 'آخرین مسیر موفق')} · ${h.value('lastPath')}\n${t('Current path', 'مسیر فعلی')} · ${store.pathSummary}'),
                                    const SizedBox(height: 12),
                                    Wrap(spacing: 8, children: [
                                      FilledButton.icon(
                                          onPressed:
                                              checking ? null : runChecks,
                                          icon: const Icon(
                                              Icons.health_and_safety_outlined),
                                          label: Text(checking
                                              ? t('Checking…', 'بررسی…')
                                              : t('Diagnose connection',
                                                  'عیب‌یابی اتصال'))),
                                      if (server != null)
                                        TextButton(
                                            onPressed: store
                                                    .testingServers.isEmpty
                                                ? () => store
                                                    .testServers([server.id])
                                                : null,
                                            child: Text(t(
                                                'Test server', 'آزمایش سرور')))
                                    ]),
                                    for (final row in results.entries)
                                      ListTile(
                                          dense: true,
                                          title:
                                              Text(localized(context, row.key)),
                                          subtitle: Text(
                                              localized(context, row.value))),
                                    if (results.isNotEmpty)
                                      TextButton.icon(
                                          onPressed: () async {
                                            await Clipboard.setData(ClipboardData(
                                                text: results.entries
                                                    .map((e) =>
                                                        '${e.key}: ${e.value}')
                                                    .join('\n')));
                                            if (mounted) {
                                              message(t('Report copied',
                                                  'گزارش کپی شد'));
                                            }
                                          },
                                          icon: const Icon(Icons.copy),
                                          label: Text(t('Copy redacted report',
                                              'کپی گزارش بدون اطلاعات شخصی'))),
                                    if (results.isNotEmpty)
                                      Wrap(children: [
                                        if (store.connectionState ==
                                                'connected' &&
                                            !store.routingPendingReconnect)
                                          TextButton(
                                              onPressed: store.reconnectToApply,
                                              child: Text(t(
                                                  'Reconnect', 'اتصال مجدد'))),
                                        if (server != null &&
                                            server.subscriptionId.isNotEmpty)
                                          TextButton(
                                              onPressed: () =>
                                                  store.updateSubscriptions(
                                                      server.subscriptionId),
                                              child: Text(t(
                                                  'Refresh subscription',
                                                  'به‌روزرسانی اشتراک'))),
                                        if (!store.backendAlive)
                                          TextButton(
                                              onPressed: store.reconnect,
                                              child: Text(t('Retry service',
                                                  'تلاش مجدد سرویس')))
                                      ]),
                                    if (h.timeline.isNotEmpty)
                                      ExpansionTile(
                                          title: Text(t('Connection events',
                                              'رویدادهای اتصال')),
                                          children: [
                                            for (final e in h.timeline)
                                              Text(
                                                  '${date(e[0])} · ${localized(context, e[1])}')
                                          ]),
                                  ],
                                  expanded: true),
                              section(
                                  Icons.alt_route,
                                  t('Domain rules & route preview',
                                      'قوانین دامنه و پیش‌نمایش مسیر'),
                                  [
                                    Text(t(
                                        'Saved routing. App exclusions take priority, then the first matching domain or subdomain. DNS follows its own settings.',
                                        'مسیر ذخیره‌شده. اولویت با استثنای برنامه، سپس اولین دامنه یا زیردامنه منطبق است. تنظیمات DNS جداست.')),
                                    TextField(
                                        controller: domain,
                                        textDirection: TextDirection.ltr,
                                        onChanged: (_) => setState(() {}),
                                        decoration: InputDecoration(
                                            labelText: t('Domain or IP',
                                                'دامنه یا نشانی آی‌پی'),
                                            hintText: 'example.com')),
                                    Row(children: [
                                      Expanded(
                                          child: DropdownButton<String>(
                                              isExpanded: true,
                                              value: apps.containsKey(app)
                                                  ? app
                                                  : '',
                                              items: [
                                                DropdownMenuItem(
                                                    value: '',
                                                    child: Text(t('Any app',
                                                        'همه برنامه‌ها'))),
                                                for (final e in apps.entries)
                                                  DropdownMenuItem(
                                                      value: e.key,
                                                      child: Text(e.value))
                                              ],
                                              onChanged: (v) => setState(
                                                  () => app = v ?? ''))),
                                      IconButton(
                                          tooltip: t('Load apps',
                                              'بارگذاری برنامه‌ها'),
                                          onPressed: store.refreshRunningApps,
                                          icon: const Icon(Icons.refresh))
                                    ]),
                                    Text(
                                        localized(
                                            context,
                                            previewRoute(
                                                s,
                                                domain.text,
                                                apps.containsKey(app)
                                                    ? app
                                                    : '')),
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleMedium),
                                    Wrap(children: [
                                      for (final action in ['proxy', 'direct'])
                                        TextButton.icon(
                                            icon: const Icon(Icons.add),
                                            onPressed: domain.text
                                                        .trim()
                                                        .isEmpty ||
                                                    InternetAddress.tryParse(
                                                            domain.text
                                                                .trim()) !=
                                                        null
                                                ? null
                                                : () => change([
                                                      '$action ${domain.text.trim().toLowerCase()}',
                                                      ...s.domainRules
                                                    ]),
                                            label: Text(action == 'proxy'
                                                ? 'VPN'
                                                : t('Direct', 'مستقیم')))
                                    ]),
                                    for (final rule in s.domainRules)
                                      ListTile(
                                          title: Text(rule),
                                          trailing: IconButton(
                                              tooltip: t('Delete', 'حذف'),
                                              icon: const Icon(
                                                  Icons.delete_outline),
                                              onPressed: () => change([
                                                    ...s.domainRules
                                                  ]..remove(rule)))),
                                  ],
                                  guide: SettingGuide.domains),
                              section(
                                  Icons.wifi,
                                  t('Network profiles', 'نمایه‌های شبکه'),
                                  [
                                    Text(
                                        '${t('Current network', 'شبکه فعلی')} · ${store.network} · MTU ${s.mtu}\n${t('Save routing and sort for this network type. Routing applies on next connect.', 'مسیریابی و ترتیب را برای این نوع شبکه ذخیره کنید. در اتصال بعدی اعمال می‌شود.')}'),
                                    ServerOrder(store),
                                    CheckboxListTile(
                                        value: _autoConnect[store.network] ??
                                            profiles[store.network]
                                                    ?['connect'] ==
                                                true,
                                        onChanged: (v) => setState(() =>
                                            _autoConnect[store.network] = v!),
                                        title: Text(t(
                                            'Connect to selected server on arrival',
                                            'اتصال خودکار با ورود به شبکه'))),
                                    CheckboxListTile(
                                        value: _blockDownload[store.network] ??
                                            profiles[store.network]
                                                    ?['blockDownload'] ==
                                                true,
                                        onChanged: (v) => setState(() =>
                                            _blockDownload[store.network] = v!),
                                        title: Text(t('Block download tests',
                                            'جلوگیری از آزمون دانلود'))),
                                    FilledButton(
                                        onPressed: ['unknown', 'none']
                                                .contains(store.network)
                                            ? null
                                            : () {
                                                profiles[store.network] = {
                                                  for (final e
                                                      in s.toJson().entries)
                                                    if ([
                                                      'routingMode',
                                                      'dnsMode',
                                                      'killSwitch',
                                                      'tunEnabled',
                                                      'splitMode',
                                                      'splitApps',
                                                      'domainRules',
                                                      'mtu'
                                                    ].contains(e.key))
                                                      e.key: e.value,
                                                  'sort': store.serverSort,
                                                  'connect': _autoConnect[
                                                          store.network] ??
                                                      profiles[store.network]
                                                              ?['connect'] ==
                                                          true,
                                                  'blockDownload': _blockDownload[
                                                          store.network] ??
                                                      profiles[store.network]?[
                                                              'blockDownload'] ==
                                                          true,
                                                };
                                                h.set('profiles', profiles);
                                              },
                                        child: Text(t(
                                            'Save for current network type',
                                            'ذخیره برای نوع شبکه کنونی'))),
                                    for (final p in profiles.entries)
                                      ListTile(
                                          title: Text(
                                              '${p.key} · ${p.value['routingMode']}'),
                                          subtitle: Text(
                                              '${p.value['sort']} · MTU ${p.value['mtu'] ?? s.mtu} · ${p.value['connect'] ? t('Auto-connect', 'خودکار') : t('Manual', 'دستی')}'),
                                          onTap: () =>
                                              store.applyProfile(p.value),
                                          trailing: IconButton(
                                              onPressed: () {
                                                profiles.remove(p.key);
                                                _autoConnect.remove(p.key);
                                                _blockDownload.remove(p.key);
                                                h.set('profiles', profiles);
                                              },
                                              icon: const Icon(
                                                  Icons.delete_outline))),
                                    toggle(
                                        'wifiTests',
                                        t('Download tests only on Wi-Fi or Ethernet',
                                            'آزمون دانلود فقط در وای‌فای یا اترنت')),
                                  ],
                                  guide: SettingGuide.profiles),
                              history(),
                              section(
                                  Icons.subscriptions_outlined,
                                  t('Subscription reminders', 'یادآوری اشتراک'),
                                  [
                                    toggle(
                                        'muteReminders',
                                        t('Mute quota, expiry and refresh alerts',
                                            'بی‌صدا کردن هشدارهای اشتراک')),
                                    for (final sub in store.subscriptions)
                                      ListTile(
                                          title: Text(store.private
                                              ? '••••'
                                              : sub.name),
                                          subtitle: Text(store.private
                                              ? '••••'
                                              : [
                                                  if (sub.traffic.hasLimit)
                                                    '${bytes((sub.traffic.total - sub.traffic.usedBytes).clamp(0, sub.traffic.total))} ${t('remaining', 'مانده')}',
                                                  if (sub.traffic.hasExp &&
                                                      sub.traffic.expire !=
                                                          null)
                                                    '${t('Expires', 'انقضا')} ${date(sub.traffic.expire!.millisecondsSinceEpoch)}',
                                                  if (sub.lastUpdate != null)
                                                    '${t('Updated', 'به‌روز شد')} ${date(sub.lastUpdate!.millisecondsSinceEpoch)}',
                                                  if (sub.lastError.isNotEmpty)
                                                    t('Refresh failed',
                                                        'خطای به‌روزرسانی')
                                                ]
                                                  .where((s) => s.isNotEmpty)
                                                  .join(' · ')),
                                          trailing: IconButton(
                                              onPressed: () => store
                                                  .updateSubscriptions(sub.id),
                                              icon: const Icon(Icons.sync))),
                                  ]),
                              section(
                                  Icons.lock_outline,
                                  t('Encrypted backup', 'پشتیبان رمزگذاری‌شده'),
                                  [
                                    if (Platform.isLinux)
                                      ListTile(
                                          title: Text(t('Desktop keyring',
                                              'دسته کلید سیستم')),
                                          subtitle: Text(store.protectedRecords
                                              ? t('Server and subscription records are encrypted.',
                                                  'اطلاعات سرورها و اشتراک‌ها رمزگذاری شده است.')
                                              : t('Save a backup first. Once enabled, opening local records requires this Linux keyring and secret-tool.',
                                                  'ابتدا پشتیبان بگیرید. پس از فعال‌سازی برای دسترسی به اطلاعات به دسته کلید لینوکس و secret-tool نیاز دارید.')),
                                          trailing: store.protectedRecords
                                              ? const Icon(Icons.lock)
                                              : TextButton(
                                                  onPressed: busy
                                                      ? null
                                                      : () async {
                                                          setState(() =>
                                                              busy = true);
                                                          await store
                                                              .enableKeyring();
                                                          if (mounted) {
                                                            setState(() =>
                                                                busy = false);
                                                          }
                                                          if (store.lastError !=
                                                              null) {
                                                            message(store
                                                                .lastError!);
                                                          }
                                                        },
                                                  child: Text(t(
                                                      'Enable', 'فعال‌سازی')))),
                                    Text(t(
                                        'Includes subscriptions, servers, favorites, routing and appearance. Keep the password to restore your file.',
                                        'شامل اشتراک‌ها، سرورها، علاقه‌مندی‌ها، مسیریابی و ظاهر. گذرواژه را برای بازیابی نگه دارید.')),
                                    if (busy) const LinearProgressIndicator(),
                                    Wrap(children: [
                                      TextButton(
                                          onPressed:
                                              busy ? null : () => backup(true),
                                          child: Text(t(
                                              'Save backup', 'ذخیره پشتیبان'))),
                                      TextButton(
                                          onPressed:
                                              busy ? null : () => backup(false),
                                          child:
                                              Text(t('Restore…', 'بازیابی…')))
                                    ]),
                                  ]),
                              section(Icons.tune, t('Preferences', 'تنظیمات'), [
                                Text(t('Language', 'زبان')),
                                Wrap(spacing: 8, children: [
                                  for (final e in {
                                    '': t('System', 'سیستم'),
                                    'en': 'English',
                                    'fa': 'فارسی'
                                  }.entries)
                                    ChoiceChip(
                                        label: Text(e.value),
                                        selected: h.value('language') == e.key,
                                        onSelected: (_) =>
                                            h.set('language', e.key))
                                ]),
                                if (!Platform.isAndroid) ...[
                                  GuideLabel(
                                      t('Desktop log retention',
                                          'نگهداری گزارش روی رایانه'),
                                      guide: SettingGuide.logRetention,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodyMedium!),
                                  Wrap(spacing: 8, children: [
                                    for (final e in {
                                      'session':
                                          t('Session only', 'فقط نشست جاری'),
                                      'small': '128 KiB',
                                      '': '1 MiB'
                                    }.entries)
                                      ChoiceChip(
                                          label: Text(e.value),
                                          selected: s.logRetention == e.key,
                                          onSelected: (_) async {
                                            await store.updateSettings(s
                                                .copyWith(logRetention: e.key));
                                            if (store.lastError != null) {
                                              message(store.lastError!);
                                            }
                                          })
                                  ]),
                                ],
                                toggle(
                                    'privacy',
                                    t('Hide server and subscription names on dashboard',
                                        'پنهان کردن نام سرور و اشتراک در داشبورد')),
                                ListTile(
                                  leading: const Icon(Icons.palette_outlined),
                                  title: Text(localized(
                                      context, 'Dashboard appearance')),
                                  trailing: const Icon(Icons.chevron_right),
                                  onTap: () => editAppearance(context, h,
                                      mobile: Platform.isAndroid),
                                ),
                                toggle(
                                    'autoTest',
                                    t('Test favorite servers hourly on Wi-Fi or Ethernet',
                                        'آزمایش ساعتی سرورهای محبوب در وای‌فای یا اترنت')),
                                if (Platform.isAndroid) ...[
                                  SwitchListTile(
                                      title: Text(t(
                                          'Lock app with device authentication',
                                          'قفل برنامه با احراز هویت دستگاه')),
                                      value: h.flag('lock'),
                                      onChanged: (v) async {
                                        try {
                                          if (await LocalAuthentication()
                                              .authenticate(
                                                  localizedReason: t(
                                                      'Unlock Connective',
                                                      'باز کردن کانکتیو'))) {
                                            h.set('lock', v);
                                          }
                                        } catch (_) {
                                          if (mounted) {
                                            message(t(
                                                'Device authentication unavailable',
                                                'احراز هویت دستگاه در دسترس نیست'));
                                          }
                                        }
                                      }),
                                  ListTile(
                                      title: Text(t(
                                          'Battery & background settings',
                                          'تنظیمات باتری و پس‌زمینه')),
                                      subtitle: battery == null
                                          ? null
                                          : Text([
                                              if (battery!['saving'] == true)
                                                t('Battery saver on',
                                                    'ذخیره نیرو فعال است'),
                                              battery!['optimized'] == true
                                                  ? t('Background use may be limited',
                                                      'فعالیت پس‌زمینه ممکن است محدود شود')
                                                  : t('Exempt from battery optimization',
                                                      'معاف از بهینه‌سازی باتری')
                                            ].join(' · ')),
                                      onTap: () async {
                                        try {
                                          await actions.invokeMethod('battery');
                                        } on PlatformException {
                                          if (mounted) {
                                            message(t(
                                                'Open battery settings manually',
                                                'تنظیمات باتری را دستی باز کنید'));
                                          }
                                        }
                                      }),
                                ],
                              ]),
                            ])));
              })));
}
