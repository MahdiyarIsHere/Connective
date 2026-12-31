part of 'settings_sections.dart';

const resolverPresets = {
  'Cloudflare · DoH': 'https://1.1.1.1/dns-query',
  'Cloudflare · DoT': 'tls://1.1.1.1',
  'Google · DoH': 'https://dns.google/dns-query',
  'Google · DoT': 'tls://dns.google',
  'Quad9 · DoH': 'https://dns.quad9.net/dns-query',
  'Quad9 · DoT': 'tls://dns.quad9.net',
  'Shecan': '178.22.122.100',
};

// Profiles are local, explicit snapshots. Do not copy server identity,
// executable paths, credentials, subscription or test URLs into preferences.
const _profileFields = {
  'tunEnabled',
  'killSwitch',
  'routingMode',
  'dnsMode',
  'domainRules',
  'splitMode',
  'splitApps',
  'mtu',
  'autoMtu',
  'stack',
  'lanMode',
  'blockQuic',
  'remoteDns',
  'localDns',
  'ipStrategy',
  'dnsCacheSec',
  'testTimeoutMs',
  'testConcurrency',
  'testRetries',
  'downloadMB',
  'mobileWorkers',
  'mobileTimeout',
  'mobileDownloadMB',
  'healthIntervalSec',
  'reconnectOnDrop',
  'disableRecovery',
  'retryLimit',
  'reconnectSec',
  'failureThreshold',
  'connectTimeoutSec',
  'resumeAfterSleep',
};

extension _SettingsActions on _SettingsSectionsState {
  Future<bool> confirm(String title, String hint) async =>
      await showDialog<bool>(
          context: context,
          builder: (c) =>
              AlertDialog(title: Text(title), content: Text(hint), actions: [
                TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: Text(t('Cancel', 'لغو'))),
                FilledButton(
                    onPressed: () => Navigator.pop(c, true),
                    child: Text(t('Confirm', 'تأیید'))),
              ])) ??
      false;

  Future<T?> pick<T extends Object>(String title, Map<T, String> items,
          [Object? selected]) =>
      showDialog<T>(
          context: context,
          builder: (c) => SimpleDialog(title: Text(title), children: [
                for (final e in items.entries)
                  ListTile(
                      title: Text(e.value),
                      selected: selected == e.key,
                      trailing:
                          selected == e.key ? const Icon(Icons.check) : null,
                      onTap: () => Navigator.pop(c, e.key)),
              ]));

  Future<String?> edit(String title, String value,
      {String? hint,
      bool numeric = false,
      bool secret = false,
      bool lines = false,
      bool Function(String)? valid,
      Map<String, String>? presets}) async {
    String? error;
    return showDialog<String>(
        context: context,
        builder: (c) => DialogFields(
            initial: [value],
            builder: (c, refresh, fields) {
              final input = fields.single;
              void submit() {
                final next = secret ? input.text : input.text.trim();
                if (valid != null && !valid(next)) {
                  refresh(() => error = t('Check the value and try again.',
                      'مقدار را بررسی کنید.'));
                  return;
                }
                Navigator.pop(c, next);
              }

              return AlertDialog(
                  scrollable: true,
                  title: Text(title),
                  content: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (hint != null) ...[
                          Text(hint),
                          const SizedBox(height: 14)
                        ],
                        TextField(
                            controller: input,
                            autofocus: presets == null,
                            obscureText: secret,
                            enableSuggestions: false,
                            autocorrect: false,
                            minLines: lines ? 3 : 1,
                            maxLines: lines ? 6 : 1,
                            keyboardType: numeric
                                ? TextInputType.number
                                : lines
                                    ? TextInputType.multiline
                                    : TextInputType.text,
                            onSubmitted: lines ? null : (_) => submit(),
                            decoration: InputDecoration(
                                border: const OutlineInputBorder(),
                                errorText: error)),
                        if (presets != null)
                          Wrap(spacing: 6, children: [
                            for (final e in presets.entries)
                              ActionChip(
                                  label: Text(e.key),
                                  onPressed: () => input.text = e.value)
                          ]),
                      ]),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(c),
                        child: Text(t('Cancel', 'لغو'))),
                    FilledButton(
                        onPressed: submit, child: Text(t('Save', 'ذخیره'))),
                  ]);
            }));
  }

  Future<void> editSubscriptions() async {
    if (store.subscriptions.isEmpty) {
      await showSubscriptionDialog(context, store, null);
      return;
    }
    final subs = store.orderedSubscriptions;
    final id = await pick(t('Edit subscription', 'ویرایش اشتراک'), {
      for (final (i, s) in subs.indexed)
        s.id: store.private ? '•••• ${i + 1}' : s.name
    });
    if (id == null || !mounted) return;
    final sub = store.subscriptions.where((s) => s.id == id).firstOrNull;
    if (sub != null) await showSubscriptionDialog(context, store, sub);
  }

  Future<void> reorder() async {
    if (store.subscriptions.isEmpty) {
      message(t('Add a subscription first.', 'ابتدا اشتراک اضافه کنید.'));
      return;
    }
    final prefs = store.insights;
    await showDialog<void>(
        context: context,
        builder: (c) => Dialog(
            child: ConstrainedBox(
                constraints:
                    const BoxConstraints(maxWidth: 500, maxHeight: 560),
                child: Column(children: [
                  ListTile(
                      title: Text(t('Pin & reorder', 'سنجاق و مرتب کردن')),
                      trailing: const CloseButton()),
                  Expanded(
                      child: ListenableBuilder(
                          listenable: Listenable.merge([store, prefs]),
                          builder: (context, _) {
                            final list = store.orderedSubscriptions;
                            final pins = prefs.group('pins');
                            return ReorderableListView.builder(
                                itemCount: list.length,
                                buildDefaultDragHandles: false,
                                onReorderItem: (from, to) {
                                  final moved = list.removeAt(from);
                                  list.insert(to, moved);
                                  prefs.set('order', <String, dynamic>{
                                    for (final (i, s) in list.indexed) s.id: i
                                  });
                                },
                                itemBuilder: (_, i) {
                                  final sub = list[i],
                                      pinned = pins[sub.id] == true;
                                  return ListTile(
                                      key: ValueKey(sub.id),
                                      title: Text(store.private
                                          ? '•••• ${i + 1}'
                                          : sub.name),
                                      leading: IconButton(
                                          tooltip: pinned
                                              ? t('Unpin', 'برداشتن سنجاق')
                                              : t('Pin', 'سنجاق'),
                                          icon: Icon(pinned
                                              ? Icons.push_pin
                                              : Icons.push_pin_outlined),
                                          onPressed: () => prefs.set(
                                                  'pins', <String, dynamic>{
                                                ...pins,
                                                sub.id: !pinned
                                              })),
                                      trailing: ReorderableDragStartListener(
                                          index: i,
                                          child: const Padding(
                                              padding: EdgeInsets.all(10),
                                              child: Icon(Icons.drag_handle))));
                                });
                          })),
                ]))));
  }

  Future<void> profiles() async {
    final prefs = store.insights;
    final profiles = prefs.group('configurations');
    final name = await pick(t('Configuration profiles', 'نمایه‌های پیکربندی'), {
      '': t('Save current settings…', 'ذخیره تنظیمات فعلی…'),
      for (final k in profiles.keys) k: k
    });
    if (!mounted || name == null) return;
    String? action;
    var key = name;
    if (name.isEmpty) {
      final newName = await edit(t('Profile name', 'نام نمایه'), '',
          valid: (s) =>
              s.isNotEmpty && s.length <= 80 && !profiles.containsKey(s));
      if (newName == null || !mounted) return;
      key = newName;
      action = 'save';
    } else {
      action = await pick(name, {
        'load': t('Apply profile', 'اعمال نمایه'),
        'save': t('Replace with current settings', 'جایگزینی با تنظیمات فعلی'),
        'delete': t('Delete', 'حذف')
      });
    }
    if (!mounted || action == null) return;
    if (action == 'load') {
      final saved = profiles[key];
      if (saved is Map) {
        await save({
          for (final field in _profileFields)
            if (saved.containsKey(field)) field: saved[field]
        });
      }
      return;
    }
    if (name.isNotEmpty &&
        !await confirm(
            name,
            action == 'save'
                ? t('Overwrite this profile?', 'این نمایه جایگزین شود؟')
                : t('Delete this profile?', 'این نمایه حذف شود؟'))) {
      return;
    }
    final updated = {...profiles}..remove(key);
    if (action == 'save') {
      final values = store.settings.toJson();
      updated[key] = {for (final field in _profileFields) field: values[field]};
    }
    prefs.set('configurations', updated);
  }

  Future<void> backups() async {
    final service = store.scheduledBackup;
    final days = await pick(
        t('Encrypted backups', 'پشتیبان رمزگذاری شده'),
        {
          0: t('Off · forget password', 'خاموش · حذف رمز'),
          1: t('Daily', 'روزانه'),
          7: t('Weekly', 'هفتگی'),
          30: t('Every 30 days', 'هر ۳۰ روز'),
          if (store.insights.value('backupDays').isNotEmpty)
            -1: t('Back up now', 'پشتیبان‌گیری اکنون')
        },
        int.tryParse(store.insights.value('backupDays')) ?? 0);
    if (days == null || !mounted) return;
    String? password;
    if (days > 0) {
      password = await edit(t('Backup password', 'رمز پشتیبان'), '',
          secret: true,
          valid: (v) => v.trim().length >= 12,
          hint: t(
              'Use at least 12 characters. Keep this password to restore copies. The system credential store protects it on this device. The app keeps seven local copies and catches up at launch.',
              'حداقل ۱۲ نویسه. برای بازیابی رمز را نگه دارید. رمز در حافظه امن سیستم و هفت نسخه روی دستگاه ذخیره می‌شوند. هنگام اجرا نسخه عقب‌افتاده ساخته می‌شود.'));
      if (password == null || !mounted) return;
      final repeat = await edit(t('Repeat password', 'تکرار رمز'), '',
          secret: true, valid: (v) => v == password);
      if (repeat == null || !mounted) return;
    }
    try {
      if (days == -1) {
        await service.runIfDue(store, force: true);
      } else {
        await service.configure(store, days, password);
      }
      if (mounted && days != 0 && store.insights.flag('backupFailed')) {
        message(t('Backup failed. Check storage and credentials.',
            'حافظه و رمز را بررسی کنید.'));
      }
    } catch (_) {
      if (mounted) {
        message(t('Secure storage unavailable or backup busy.',
            'حافظه امن در دسترس نیست یا پشتیبان‌گیری در حال انجام است.'));
      }
    }
  }

  Future<void> exportBackup() async {
    try {
      final service = store.scheduledBackup;
      final files = await service.copies();
      if (!mounted) return;
      if (files.isEmpty) {
        message(t('No scheduled copies yet.', 'هنوز پشتیبانی موجود نیست.'));
        return;
      }
      final selected = await pick<File>(t('Export a copy', 'صدور نسخه'), {
        for (final f in files)
          f: (await f.lastModified()).toString().split('.').first
      });
      if (selected != null) await service.exportCopy(selected);
    } catch (_) {
      if (mounted) {
        message(t('Could not export backup.', 'صدور پشتیبان ممکن نیست.'));
      }
    }
  }

  Future<void> trusted() async {
    final names = await edit(
        t('Trusted Wi-Fi', 'وای‌فای مطمئن'), store.insights.value('trusted'),
        lines: true,
        hint: t(
            'One exact network name per line. Android needs precise location and Location services to read Wi-Fi names. If unavailable, auto-connect stays enabled.',
            'هر نام دقیق در یک خط. دسترسی مکان دقیق و خدمات مکان لازم است. در صورت عدم دسترسی، اتصال خودکار فعال می‌ماند.'));
    if (names == null || !mounted) return;
    store.insights.set('trusted', names);
    if (names.isNotEmpty) {
      var granted = false;
      try {
        granted = await AppStore.mobileActions
                .invokeMethod<bool>('trustedPermission') ==
            true;
      } catch (_) {/* Treat a missing bridge as unavailable permission. */}
      if (mounted && !granted) {
        message(t('Enable precise location in Android settings.',
            'دسترسی مکان دقیق را در تنظیمات اندروید فعال کنید.'));
      }
    }
  }

  Future<void> widgetServer() async {
    final selected = await pick(
        t('Widget server', 'سرور ابزارک'),
        {
          '': t('Current selection', 'انتخاب فعلی'),
          for (final (i, s) in store.servers.indexed)
            if (!s.isInfoEntry)
              s.id: store.private ? '•••• ${i + 1}' : s.displayName
        },
        store.insights.value('widgetServer'));
    if (selected != null) store.insights.set('widgetServer', selected);
  }

  Future<void> readPause() async {
    try {
      final until =
          await AppStore.mobileActions.invokeMethod<int>('pauseUntil') ?? 0;
      if (mounted) updatePause(DateTime.fromMillisecondsSinceEpoch(until));
    } catch (_) {/* Older platform bridge. */}
  }

  Future<void> pause(bool cancel) async {
    if (!cancel && store.connectionState != 'connected') {
      message(t('Connect first.', 'ابتدا متصل شوید.'));
      return;
    }
    final duration = cancel
        ? 0
        : await pick(t('Disconnect temporarily', 'قطع موقت اتصال'), {
            for (final n in [5, 15, 30, 60]) n: t('$n minutes', '$n دقیقه')
          });
    if (duration == null || !mounted) return;
    if (!cancel &&
        !await confirm(
            t('Pause VPN?', 'توقف موقت VPN؟'),
            t('Traffic may go directly until the VPN resumes. Android may delay the scheduled resume.',
                'تا اتصال مجدد، ترافیک ممکن است مستقیم عبور کند. اندروید ممکن است اتصال بعدی را به تأخیر بیندازد.'))) {
      return;
    }
    try {
      await AppStore.mobileActions
          .invokeMethod<void>('pause', {'minutes': duration});
      await readPause();
    } catch (_) {
      if (mounted) {
        message(t('Could not update VPN pause.', 'تغییر توقف موقت ممکن نیست.'));
      }
    }
  }
}
