import 'dart:io';

import 'package:flutter/material.dart';

import '../components/subscription_card.dart';
import '../models/settings.dart';
import '../state/app_store.dart';
import 'common.dart' show DialogFields;
import 'guide_label.dart';
import 'server_order.dart';
import 'app_picker.dart';
import 'service_tests.dart';
import 'setup.dart';

part 'settings_actions.dart';

/// Shared settings for the two shells. Values always come from the store, so
/// a failed settings.update cannot leave the switch showing an unsaved value.
class SettingsSections extends StatefulWidget {
  const SettingsSections(
      {super.key,
      required this.store,
      this.mobile = false,
      this.mtuEditor,
      this.additional = const {}});
  final AppStore store;
  final bool mobile;
  final Widget? mtuEditor;
  final Map<String, Widget> additional;
  @override
  State<SettingsSections> createState() => _SettingsSectionsState();
}

class _SettingsSectionsState extends State<SettingsSections> {
  AppStore get store => widget.store;
  bool get mobile => widget.mobile;
  final search = TextEditingController();
  final open = <String>{};
  bool pickingApp = false;
  DateTime? pausedUntil;
  void updatePause(DateTime time) => setState(() => pausedUntil = time);
  String t(String en, String fa) => tr(context, en, fa);

  @override
  void initState() {
    super.initState();
    if (mobile) readPause();
  }

  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  void message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> save(Map<String, dynamic> changes) async {
    await store.updateSettings(store.settings.patch(changes));
    if (store.lastError != null) message(store.lastError!);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: Listenable.merge([store, store.insights]),
      builder: (context, _) => panel());

  Widget panel() {
    final query = search.text.trim().toLowerCase();
    final colors = Theme.of(context).colorScheme;
    final prefs = store.insights;
    final current = store.settings.toJson();
    final defaults = const AppSettings().toJson();
    final sections = <Widget>[];
    final standard = t('Default', 'پیش‌فرض');
    final same = t('Same as Wi-Fi', 'مانند وای‌فای');
    final units = t('s', 'ثانیه');
    final unlimited = t('Unlimited', 'نامحدود');
    var entries = <Widget>[];
    var keys = <String>{}, localKeys = <String>{};
    late String title;
    late IconData icon;

    void start(String heading, IconData symbol) {
      title = heading;
      icon = symbol;
      entries = [];
      keys = {};
      localKeys = {};
    }

    bool matches(String terms) =>
        query.isEmpty || terms.toLowerCase().contains(query);
    void row(String label, String detail, VoidCallback tap,
        {Widget? trailing, String tags = '', SettingGuide? guide}) {
      if (!matches('$title $label $detail $tags')) return;
      entries.add(ListTile(
          dense: true,
          title: guide == null
              ? Text(label)
              : GuideLabel(label,
                  guide: guide, style: Theme.of(context).textTheme.bodyMedium!),
          subtitle: detail.isEmpty ? null : Text(detail),
          trailing: trailing ?? const Icon(Icons.chevron_right, size: 19),
          onTap: tap));
    }

    void finish({Future<void> Function()? extraReset}) {
      if (entries.isEmpty) return;
      final name = title, fields = keys, local = localKeys;
      final expanded = query.isNotEmpty || open.contains(name);
      sections.add(
          Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        ListTile(
          key: ValueKey(name),
          leading: Icon(icon, color: colors.primary),
          title:
              Text(name, style: const TextStyle(fontWeight: FontWeight.w600)),
          trailing: query.isNotEmpty
              ? null
              : Icon(expanded ? Icons.expand_less : Icons.expand_more),
          onTap: query.isNotEmpty
              ? null
              : () => setState(() {
                    if (!open.remove(name)) open.add(name);
                  }),
        ),
        if (expanded) ...[
          ...entries,
          if (query.isEmpty &&
              (fields.isNotEmpty || local.isNotEmpty || extraReset != null))
            Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton.icon(
                    onPressed: () async {
                      if (!await confirm(
                          '${t('Reset', 'بازنشانی')} $name?',
                          t('Restore defaults for this section. Saved profiles, subscription records and backup files will be kept.',
                              'پیش‌فرض‌های این بخش بازیابی می‌شود. نمایه‌ها، اشتراک‌ها و فایل‌های پشتیبان حفظ می‌شوند.'))) {
                        return;
                      }
                      try {
                        if (extraReset != null) await extraReset();
                        for (final key in local) {
                          prefs.set(key, null);
                        }
                        await save({for (final k in fields) k: defaults[k]});
                      } catch (_) {
                        message(t(
                            'Could not reset all settings. Check secure storage.',
                            'بازنشانی کامل نشد. حافظهٔ امن را بررسی کنید.'));
                      }
                    },
                    icon: const Icon(Icons.restart_alt, size: 18),
                    label: Text(t('Reset section', 'بازنشانی بخش')))),
        ],
      ]));
    }

    void toggle(String k, String label,
        {bool local = false,
        bool inverse = false,
        String hint = '',
        SettingGuide? guide}) {
      (local ? localKeys : keys).add(k);
      final value = (local ? prefs.flag(k) : current[k] == true) != inverse;
      void change() {
        if (local) {
          if (k == 'reasons' && !value && !store.notificationsEnabled) {
            store.setNotifications(true);
          }
          prefs.set(k, value == inverse);
        } else {
          save({k: value == inverse});
        }
      }

      row(label, hint, change,
          guide: guide,
          trailing: Switch(value: value, onChanged: (_) => change()));
    }

    void choice(String k, String label, Map<Object, String> choices,
        {String hint = '', bool local = false}) {
      (local ? localKeys : keys).add(k);
      final v =
          local ? prefs.value(k, choices.keys.first as String) : current[k];
      row(label, [choices[v] ?? '$v', if (hint.isNotEmpty) hint].join(' · '),
          () async {
        final next = await pick(label, choices, v);
        if (next == null) return;
        if (local) {
          prefs.set(k, next);
        } else {
          await save({k: next});
        }
      },
          tags: choices.values.join(' '),
          guide: k == 'dnsMode' ? SettingGuide.dns : null);
    }

    void number(String k, String label, int min, int max,
        {String suffix = '', String? zero}) {
      keys.add(k);
      final value = current[k];
      row(label, value == 0 && zero != null ? zero : '$value $suffix',
          () async {
        final input = await edit(label, '$value',
            hint: '$min–$max $suffix${zero == null ? '' : ' · 0 = $zero'}',
            numeric: true, valid: (s) {
          final n = int.tryParse(s);
          return n != null && (n == 0 && zero != null || n >= min && n <= max);
        });
        if (input != null) await save({k: int.parse(input)});
      });
    }

    void text(String k, String label, String hint, {bool dns = false}) {
      keys.add(k);
      final v = current[k] as String;
      row(
          label,
          v.isEmpty
              ? hint
              : store.private
                  ? '••••'
                  : v, () async {
        final next = await edit(label, v,
            hint: hint, presets: dns ? resolverPresets : null);
        if (next != null) {
          await save(
              {k: next, if (dns && next.isNotEmpty) 'dnsMode': 'custom'});
        }
      },
          tags: dns ? 'DoH DoT ${resolverPresets.keys.join(' ')}' : hint,
          guide: k == 'connectionTestUrl' ? SettingGuide.delay : null);
    }

    start(t('Connection', 'اتصال'), Icons.power_settings_new);
    if (!mobile) {
      toggle('autoConnect',
          t('Auto-connect on launch', 'اتصال خودکار هنگام اجرا'));
    }
    toggle(mobile ? 'reconnectOnDrop' : 'disableRecovery',
        t('Reconnect automatically', 'اتصال مجدد خودکار'),
        inverse: !mobile,
        guide: mobile ? SettingGuide.reconnect : null,
        hint: t('Retry the same server after a drop.',
            'پس از قطعی، همان سرور دوباره امتحان می‌شود.'));
    choice('reconnectSec', t('Retry interval', 'فاصله تلاش مجدد'), {
      0: mobile
          ? '$standard · 15 $units'
          : t('Health check interval', 'فاصله بررسی سلامت'),
      for (final v in [5, 10, 15, 30]) v: '$v $units'
    });
    number(
        'retryLimit', t('Maximum retry attempts', 'حداکثر تلاش مجدد'), 1, 100,
        zero: unlimited);
    number('healthIntervalSec', t('Health check interval', 'فاصله بررسی سلامت'),
        5, 600,
        suffix: units);
    number(
        'failureThreshold',
        t('Consecutive failures before recovery', 'تعداد خطا پیش از بازیابی'),
        1,
        10,
        zero: '$standard (${mobile ? 3 : 2})');
    number('connectTimeoutSec', t('Connection timeout', 'مهلت اتصال'), 5, 180,
        suffix: units, zero: '180 $units');
    if (!mobile) {
      toggle('resumeAfterSleep',
          t('Check connection after sleep', 'بررسی اتصال پس از خواب'));
    }
    toggle(
        'reasons', t('Notify with disconnect reason', 'اعلان دلیل قطع اتصال'),
        local: true,
        hint: t('Details are hidden in privacy mode.',
            'جزئیات در حالت خصوصی پنهان می‌شود.'));
    finish();

    start(t('Link devices & import', 'اتصال دستگاه‌ها و ورود اطلاعات'),
        Icons.devices_rounded);
    row(
        'Connective Link',
        t('Transfer servers and subscriptions over Wi-Fi.',
            'انتقال سرورها و اشتراک‌ها با وای‌فای.'),
        () => showLink(context, store),
        tags: 'pair QR code');
    row(
        t('Import from another app', 'ورود از برنامه‌ای دیگر'),
        t('Find profiles or open a saved export.',
            'جستجوی نمایه‌ها یا باز کردن فایل خروجی.'),
        () => showMigration(context, store),
        tags: 'V2Ray Hiddify Happ V2Box Karing');
    finish();

    start(t('Per-app servers', 'سرور جداگانه برای هر برنامه'),
        Icons.alt_route_rounded);
    toggle('perAppServers',
        t('Assign servers to apps', 'تعیین سرور برای برنامه‌ها'),
        hint: t(
            'Requires TUN. Other apps keep your selected server. Domain and bypass rules take priority.',
            'نیاز به TUN دارد. بقیه برنامه‌ها از سرور انتخابی استفاده می‌کنند. قوانین دامنه و عبور مستقیم اولویت دارند.'));
    keys.add('appRoutes');
    if (store.settings.perAppServers || store.settings.appRoutes.isNotEmpty) {
      final routes = store.settings.appRoutes;
      final names = serverChoices(store);
      Future<void> assign(String app, String? id) async {
        await store.setAppServer(app, id);
        if (store.lastError != null) message(store.lastError!);
      }

      Future<void> edit(String app) async {
        final id = await pickItem(context, app, serverChoices(store));
        if (id != null && mounted) await assign(app, id);
      }

      for (final e in routes.entries) {
        row(
            e.key,
            [
              if (!store.settings.perAppServers) t('Off', 'خاموش'),
              names[e.value] ??
                  t('Missing server • choose another',
                      'سرور یافت نشد • سرور دیگری انتخاب کنید'),
            ].join(' · '),
            () => edit(e.key),
            trailing: IconButton(
                onPressed: () => assign(e.key, null),
                icon: const Icon(Icons.close),
                tooltip: t('Use default server', 'استفاده از سرور پیش‌فرض')));
      }
      if (store.settings.perAppServers && routes.length < 32) {
        row(
            t('Add app', 'افزودن برنامه'),
            t('Reconnect to apply • unidentified traffic uses the default.',
                'برای اعمال دوباره متصل شوید. ترافیک ناشناس از پیش‌فرض استفاده می‌کند.'),
            () async {
          if (names.isEmpty) {
            message(t('Add a server first.', 'ابتدا سرور اضافه کنید.'));
            return;
          }
          if (pickingApp) return;
          pickingApp = true;
          try {
            final app = await pickApp(context, store);
            if (mounted && app != null && store.settings.perAppServers) {
              await edit(app);
            }
          } finally {
            pickingApp = false;
          }
        }, trailing: Icon(Icons.add_circle_outline, color: colors.primary));
      }
    }
    finish();
    start(t('Server testing', 'آزمایش سرورها'), Icons.speed);
    row(
        t('Test apps & websites', 'آزمایش برنامه‌ها و وب‌سایت‌ها'),
        t('Compare all servers using real web requests.',
            'مقایسه تمام سرورها با درخواست واقعی وب.'),
        () => showServiceTests(
            context, store, serverChoices(store).keys.toList()));
    text(
        'connectionTestUrl',
        t('Latency test URL', 'نشانی آزمایش تأخیر'),
        t('HTTP or HTTPS · clear to restore default',
            'HTTP یا HTTPS · برای بازنشانی پاک کنید'));
    number('testTimeoutMs', t('Test timeout', 'مهلت آزمایش'), 500, 60000,
        suffix: 'ms');
    number('testConcurrency',
        t('Concurrent latency tests', 'آزمایش‌های هم‌زمان تأخیر'), 1, 50);
    number('testRetries',
        t('Retries per failed test', 'تلاش مجدد برای هر آزمایش ناموفق'), 0, 5);
    final sizes = {
      for (final n in [1, 5, 10, 50]) n: '$n MB'
    };
    choice(
        'downloadMB',
        t('Download size per attempt', 'حجم دانلود در هر تلاش'),
        {0: '$standard · 10 MB', ...sizes});
    text('downloadUrl', t('Download test URL', 'نشانی آزمایش دانلود'),
        'Cloudflare · $standard');
    toggle('testOnRefresh',
        t('Test after subscription refresh', 'آزمایش پس از بروزرسانی اشتراک'),
        local: true);
    toggle(
        'retestFailed',
        t('Retest failed servers every 15 minutes',
            'آزمایش دوباره سرورهای ناموفق هر ۱۵ دقیقه'),
        local: true);
    toggle(
        'wifiTests',
        t('Download tests on Wi-Fi or Ethernet only',
            'دانلود آزمایشی فقط با وای‌فای یا اترنت'),
        local: true);
    number('mobileTimeout', t('Cellular timeout', 'مهلت اینترنت همراه'), 500,
        60000,
        suffix: 'ms', zero: same);
    number(
        'mobileWorkers',
        t('Concurrent tests on cellular',
            'آزمایش‌های هم‌زمان با اینترنت همراه'),
        1,
        50,
        zero: same);
    choice(
        'mobileDownloadMB',
        t('Cellular download size', 'حجم دانلود با اینترنت همراه'),
        {0: same, ...sizes});
    finish();

    start(t('DNS & networking', 'DNS و شبکه'), Icons.dns_outlined);
    choice('dnsMode', t('DNS mode', 'حالت DNS'), {
      'proxy-aware': t('Through proxy', 'از طریق پراکسی'),
      'system': t('System', 'سیستم'),
      'custom': t('Custom', 'سفارشی')
    });
    final resolverHint = t(
        'IP, https://host/dns-query (DoH) or tls://host (DoT). Saving enables Custom DNS.',
        'آی‌پی یا نشانی DoH یا DoT. ذخیره، DNS سفارشی را فعال می‌کند.');
    text(
        'remoteDns',
        t('Remote DNS · through proxy', 'DNS راه دور · با پراکسی'),
        resolverHint,
        dns: true);
    text(
        'localDns',
        t('Local DNS · direct and bootstrap', 'DNS محلی · مستقیم و اولیه'),
        resolverHint,
        dns: true);
    choice('ipStrategy', t('IP preference', 'ترجیح آی‌پی'), {
      '': standard,
      'prefer_ipv4': t('Prefer IPv4', 'اولویت IPv4'),
      'prefer_ipv6': t('Prefer IPv6', 'اولویت IPv6'),
      'ipv4_only': t('IPv4 only', 'فقط IPv4'),
      'ipv6_only': t('IPv6 only', 'فقط IPv6')
    });
    number('dnsCacheSec', t('DNS cache duration (TTL)', 'مدت کش DNS'), 1, 86400,
        suffix: units, zero: standard);
    choice('stack', t('TUN stack', 'پشته TUN'), {
      '': standard,
      'system': 'System',
      'gvisor': 'gVisor',
      'mixed': 'Mixed'
    });
    toggle('autoMtu', t('Detect MTU automatically', 'تشخیص خودکار MTU'),
        hint: t('Use the physical interface MTU when available.',
            'استفاده از MTU رابط فیزیکی در صورت دسترسی.'));
    if (widget.mtuEditor case final editor?) {
      keys.add('mtu');
      if (matches('$title Manual MTU presets MTU دستی')) entries.add(editor);
    } else {
      number('mtu', t('Manual MTU', 'MTU دستی'), AppSettings.mtuMin,
          AppSettings.mtuMax);
    }
    choice('lanMode', t('LAN traffic', 'ترافیک شبکه محلی'), {
      '': t('Follow routing mode', 'طبق مسیریابی'),
      'direct': t('Bypass VPN', 'عبور مستقیم'),
      'proxy': t('Through VPN', 'از طریق VPN')
    });
    toggle('blockQuic', t('Block QUIC (UDP 443)', 'مسدود کردن QUIC (UDP 443)'));
    finish();

    start(t('Subscriptions', 'اشتراک‌ها'), Icons.subscriptions_outlined);
    toggle('updateOnStart', t('Refresh at startup', 'بروزرسانی هنگام اجرا'));
    toggle('autoSyncSubs', t('Refresh on schedule', 'بروزرسانی زمان‌بندی‌شده'),
        guide: SettingGuide.sync);
    choice('subRoute', t('Refresh connection', 'مسیر بروزرسانی'), {
      '': t('Automatic', 'خودکار'),
      'direct': t('Direct', 'مستقیم'),
      'vpn': t('Connected VPN or proxy only', 'فقط VPN یا پراکسی متصل')
    });
    toggle(
        'keepDuplicates', t('Remove duplicate servers', 'حذف سرورهای تکراری'),
        inverse: true);
    toggle('rememberGroups',
        t('Remember expanded groups', 'به خاطر سپردن گروه‌های باز'),
        local: true);
    row(
        t('Refresh intervals & User-Agent', 'فاصله بروزرسانی و User-Agent'),
        t('Edit each subscription separately', 'ویرایش جداگانه هر اشتراک'),
        editSubscriptions);
    row(
        t('Pin & reorder subscriptions', 'سنجاق و مرتب کردن اشتراک‌ها'),
        t('Drag to reorder within pinned or unpinned groups.',
            'برای تغییر ترتیب، اشتراک را بکشید.'),
        reorder);
    for (final expand in [true, false]) {
      row(
          expand
              ? t('Expand all groups', 'باز کردن همه گروه‌ها')
              : t('Collapse all groups', 'بستن همه گروه‌ها'),
          '',
          () => store.expandGroups({
                for (final s in store.subscriptions) s.id: expand,
              }),
          trailing: Icon(expand ? Icons.unfold_more : Icons.unfold_less));
    }
    finish(extraReset: () async => store.resetGroups());

    if (mobile) {
      start(t('Mobile', 'موبایل'), Icons.phone_android);
      toggle('autoConnect',
          t('Auto-connect on launch', 'اتصال خودکار هنگام اجرا'));
      toggle('boot', t('Connect after reboot', 'اتصال مجدد پس از راه‌اندازی'),
          local: true,
          hint: t('Connect manually once to grant VPN permission.',
              'برای مجوز VPN یک بار دستی متصل شوید.'));
      toggle('skipWifi',
          t('Allow auto-connect on Wi-Fi', 'اتصال خودکار با وای‌فای'),
          local: true, inverse: true);
      toggle('skipCellular',
          t('Allow auto-connect on cellular', 'اتصال خودکار با اینترنت همراه'),
          local: true, inverse: true);
      localKeys.addAll(['trusted', 'widgetServer']);
      row(
          t('Trusted Wi-Fi exceptions', 'استثناهای وای‌فای مطمئن'),
          t('Skip auto-connect on these networks.',
              'در این شبکه‌ها خودکار متصل نشو.'),
          trusted);
      choice(
          'tile',
          t('Quick Settings tile', 'کاشی تنظیمات سریع'),
          {
            'toggle': t('Toggle VPN', 'تغییر وضعیت VPN'),
            'servers': t('Show servers', 'نمایش سرورها'),
            'open': t('Open app', 'باز کردن برنامه')
          },
          local: true);
      row(
          t('Home screen widget server', 'سرور ابزارک صفحه اصلی'),
          prefs.value('widgetServer').isEmpty
              ? t('Current selection', 'انتخاب فعلی')
              : t('Specific server', 'سرور مشخص'),
          widgetServer);
      toggle(
          'details',
          t('Show server in persistent notification',
              'نمایش سرور در اعلان دائمی'),
          local: true);
      final paused = pausedUntil?.isAfter(DateTime.now()) == true &&
          store.connectionState != 'connected';
      row(
          paused
              ? t('Cancel scheduled resume', 'لغو اتصال زمان‌بندی شده')
              : t('Pause VPN', 'توقف موقت VPN'),
          paused
              ? '$pausedUntil'
              : t('5, 15, 30 or 60 minutes', '۵، ۱۵، ۳۰ یا ۶۰ دقیقه'),
          () => pause(paused));
      toggle('vibrate',
          t('Vibrate on connection changes', 'لرزش هنگام تغییر اتصال'),
          local: true);
      toggle(
          'haptics', t('Connection button haptics', 'بازخورد لمسی دکمه اتصال'),
          local: true);
      finish(extraReset: () async {
        if (paused) await pause(true);
      });
    }

    start(t('Advanced', 'پیشرفته'), Icons.tune);
    choice('logLevel', t('Core log level', 'سطح گزارش هسته'), {
      '': '$standard · Warning',
      'error': 'Error',
      'warn': 'Warning',
      'info': 'Info',
      'debug': 'Debug'
    });
    if (!mobile) {
      text(
          'corePath',
          t('sing-box executable path', 'مسیر فایل اجرایی sing-box'),
          t('Absolute path to a trusted binary. Clear for automatic discovery.',
              'مسیر کامل فایل معتبر. برای تشخیص خودکار پاک کنید.'));
    }
    number('clashApiPort', t('Clash API port', 'درگاه Clash API'), 1, 65535);
    row(
        t('Configuration profiles', 'نمایه‌های پیکربندی'),
        t('Save or load routing, DNS, connection and test preferences.',
            'ذخیره و بارگذاری تنظیمات مسیریابی، DNS، اتصال و آزمایش.'),
        profiles);
    final days = prefs.value('backupDays');
    row(
        t('Scheduled encrypted backups', 'پشتیبان رمزگذاری شده زمان‌بندی‌شده'),
        prefs.flag('backupFailed')
            ? t('Last backup failed. Check storage and credentials.',
                'آخرین پشتیبان ناموفق بود. حافظه و رمز را بررسی کنید.')
            : days.isEmpty
                ? t('Off', 'خاموش')
                : t('Every $days days · while running',
                    'هر $days روز · هنگام اجرا'),
        backups);
    row(
        t('Export scheduled backup', 'صدور پشتیبان زمان‌بندی شده'),
        prefs.value('lastBackup').split('.').first.replaceAll('T', ' '),
        exportBackup);
    finish(extraReset: () => store.scheduledBackup.configure(store, 0));
    final additional = [
      for (final entry in widget.additional.entries)
        if (matches(entry.key)) entry.value
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Material(
          color: colors.surface,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
                padding: const EdgeInsets.all(12),
                child: TextField(
                    controller: search,
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                        hintText: t('Search settings', 'جستجوی تنظیمات'),
                        prefixIcon: const Icon(Icons.search),
                        isDense: true,
                        border: const OutlineInputBorder(
                            borderRadius:
                                BorderRadius.all(Radius.circular(12))),
                        suffixIcon: search.text.isEmpty
                            ? null
                            : IconButton(
                                onPressed: () => setState(search.clear),
                                icon: const Icon(Icons.close))))),
            if (sections.isEmpty && additional.isEmpty)
              Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(t('No matching settings', 'نتیجه‌ای پیدا نشد'))),
            for (final section in sections) ...[
              Divider(height: 1, color: colors.outlineVariant),
              section
            ],
            if (store.routingPendingReconnect)
              ListTile(
                  leading: const Icon(Icons.refresh),
                  title: Text(t('Reconnect to apply changes',
                      'اتصال مجدد برای اعمال تغییرات')),
                  onTap: store.reconnectToApply),
          ])),
      if (additional.isNotEmpty)
        Padding(
            padding: const EdgeInsets.only(top: 20),
            child: LayoutBuilder(builder: (_, box) {
              final wide = !mobile && box.maxWidth >= 1000;
              return Wrap(spacing: 18, runSpacing: 18, children: [
                for (final child in additional)
                  SizedBox(
                      width: wide ? (box.maxWidth - 18) / 2 : box.maxWidth,
                      child: child)
              ]);
            }))
    ]);
  }
}
