part of 'setup.dart';

class _LinkPage extends StatefulWidget {
  const _LinkPage(this.store, this.receive);
  final AppStore store;
  final bool receive;
  @override
  State<_LinkPage> createState() => _LinkPageState();
}

class _LinkPageState extends State<_LinkPage> {
  String t(String en, String fa) => tr(context, en, fa);
  final input = TextEditingController();
  LinkSender? sender;
  Timer? clock;
  int remaining = 0;
  bool manual = false,
      busy = false,
      saving = false,
      sent = false,
      imported = false;
  late bool receiving = widget.receive;
  String? peer, error;
  Document? records;
  Completer<void>? cancel;
  List<InternetAddress> addresses = [];

  @override
  void dispose() {
    clock?.cancel();
    sender?.close();
    cancel?.complete();
    input.dispose();
    super.dispose();
  }

  Future<void> send([InternetAddress? address]) async {
    if (busy || sender != null || receiving) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (address == null) {
        addresses = await LinkSender.addresses();
        if (!mounted) return;
        if (addresses.isEmpty) {
          error = t('Join a private IPv4 Wi-Fi or Ethernet network first.',
              'ابتدا به شبکه خصوصی IPv4 با وای‌فای یا کابل متصل شوید.');
          return;
        }
        if (addresses.length > 1) return;
        address = addresses.single;
      }
      addresses = [];
      final data = await Backup.snapshot(widget.store);
      if (!mounted) return;
      if ((data['servers'] as List).isEmpty &&
          (data['subscriptions'] as List).isEmpty) {
        error = t('Add servers or subscriptions before sending.',
            'پیش از ارسال، سرور یا اشتراک اضافه کنید.');
        return;
      }
      final session = await LinkSender.start(address, data);
      if (!mounted) {
        session.close();
        return;
      }
      sender = session;
      records = data;
      final end = DateTime.now().add(const Duration(minutes: 2));
      remaining = 120;
      clock = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) {
          setState(() => remaining =
              end.difference(DateTime.now()).inSeconds.clamp(0, 120));
        }
      });
      session.peer.then((ip) {
        if (mounted && session == sender) setState(() => peer = ip);
      });
      session.done.then((ok) {
        if (!mounted || session != sender) return;
        clock?.cancel();
        setState(() {
          sent = ok;
          if (!ok) {
            error = t(
                'Link expired or interrupted. Create a new code to retry.',
                'اتصال منقضی یا قطع شد. کد جدید بسازید.');
          }
          sender = null;
          records = null;
          peer = null;
          busy = false;
        });
      });
    } on FormatException {
      if (mounted) {
        error = t(
            'Transfer too large. Use an encrypted backup for more than 8 MB.',
            'حجم انتقال زیاد است. برای بیش از ۸ مگابایت از پشتیبان رمزگذاری شده استفاده کنید.');
      }
    } catch (_) {
      if (mounted) {
        error = t(
            'Could not start Link. Check your local network and try again.',
            'راه‌اندازی ممکن نشد. شبکه محلی را بررسی و دوباره تلاش کنید.');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> scan() async {
    if (busy || ModalRoute.isCurrentOf(context) != true) return;
    final text = await Navigator.push<String>(
        context, MaterialPageRoute(builder: (_) => const QrScannerPage()));
    if (mounted && text != null && ModalRoute.isCurrentOf(context) == true) {
      await receive(text);
    }
  }

  Future<void> receive(String text) async {
    if (busy) return;
    final LinkCode code;
    try {
      code = LinkCode.parse(text);
    } on FormatException {
      setState(() => error = t(
          'Scan a Connective Link QR or enter all 9 groups of the code.',
          'کد QR کانکتیو لینک را اسکن یا هر ۹ گروه کد را وارد کنید.'));
      return;
    }
    input.clear();
    final attempt = cancel = Completer<void>();
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final data = await code.receive(cancel: attempt.future);
      if (mounted && cancel == attempt) records = data;
    } catch (_) {
      if (mounted && cancel == attempt) {
        error = t(
            'Could not receive. Check the code, same Wi-Fi and firewall. Ask the sender to approve within 40 seconds.',
            'دریافت ممکن نشد. کد، وای‌فای مشترک و دیوار آتش را بررسی کنید. فرستنده باید تا ۴۰ ثانیه تأیید کند.');
      }
    } finally {
      if (mounted && cancel == attempt) {
        setState(() {
          busy = false;
          cancel = null;
        });
      }
    }
  }

  Future<void> merge() async {
    if (saving || records == null) return;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      await Backup.mergeLink(widget.store, records!);
      if (mounted) {
        setState(() {
          imported = true;
          records = null;
        });
      }
    } catch (_) {
      if (mounted) {
        error = t(
            'Could not merge these records. Check the sender’s profiles and try again.',
            'ادغام اطلاعات ممکن نشد. نمایه‌های فرستنده را بررسی و دوباره تلاش کنید.');
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  String get counts {
    final servers = (records!['servers'] as List).length;
    final subs = (records!['subscriptions'] as List).length;
    return t('Servers: $servers • Subscriptions: $subs',
        '$servers سرور • $subs اشتراک');
  }

  @override
  Widget build(BuildContext context) => PopScope(
      canPop: !saving,
      child: _SetupLayout(title: 'Connective Link', children: [
        if (sent || imported) ...[
          _Intro(
              '🎉',
              imported
                  ? t('Profiles merged', 'نمایه‌ها ادغام شدند')
                  : t('Transfer sent', 'اطلاعات ارسال شد'),
              imported
                  ? t('Your settings and selected server are unchanged. Choose a server on the dashboard to connect.',
                      'تنظیمات و سرور انتخابی تغییر نکرده‌اند. برای اتصال در صفحه اصلی یک سرور انتخاب کنید.')
                  : t('Review and import the profiles on the other device. This code has expired.',
                      'نمایه‌ها را در دستگاه دیگر بررسی و وارد کنید. این کد منقضی شده است.')),
          FilledButton(
              onPressed: () => Navigator.pop(context, imported),
              child: Text(t('Done', 'تمام'))),
        ] else if (busy || saving) ...[
          _Intro(
              '🔐',
              saving
                  ? t('Merging profiles…', 'ادغام نمایه‌ها…')
                  : receiving
                      ? t('Approve on the sending device',
                          'در دستگاه فرستنده تأیید کنید')
                      : t('Preparing transfer…', 'آماده‌سازی انتقال…'),
              t('Keep Connective open on both devices.',
                  'کانکتیو را در هر دو دستگاه باز نگه دارید.')),
          const LinearProgressIndicator(),
          if (cancel != null)
            TextButton(
                onPressed: () => setState(() {
                      cancel?.complete();
                      cancel = null;
                      busy = false;
                    }),
                child: Text(t('Cancel', 'لغو'))),
        ] else if (receiving && records != null) ...[
          _Intro('📥', t('Review transfer', 'بررسی انتقال'), counts),
          Text(t(
              'Only import from a device you trust. Subscription providers may receive update requests. Existing matches, settings and your selected server are kept.',
              'فقط از دستگاه مورد اعتماد وارد کنید. ارائه‌دهندگان اشتراک ممکن است درخواست به‌روزرسانی دریافت کنند. موارد مشابه، تنظیمات و سرور انتخابی حفظ می‌شوند.')),
          const SizedBox(height: 20),
          FilledButton(
              onPressed: merge,
              child: Text(t('Merge profiles', 'ادغام نمایه‌ها'))),
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(t('Discard', 'حذف انتقال'))),
        ] else if (receiving) ...[
          _Intro(
              '📲',
              t('Receive profiles', 'دریافت نمایه‌ها'),
              t('On the other device, open Settings → Link devices & import → Connective Link → Send. Use the same Wi-Fi.',
                  'در دستگاه دیگر به تنظیمات ← اتصال دستگاه‌ها و ورود اطلاعات ← Connective Link ← ارسال بروید. از وای‌فای مشترک استفاده کنید.')),
          if (Platform.isAndroid) ...[
            FilledButton.icon(
                onPressed: scan,
                icon: const Icon(Icons.qr_code_scanner),
                label: Text(t('Scan QR code', 'اسکن کد QR'))),
            const SizedBox(height: 18),
          ],
          TextField(
              controller: input,
              autocorrect: false,
              enableSuggestions: false,
              textDirection: TextDirection.ltr,
              textCapitalization: TextCapitalization.characters,
              maxLength: 80,
              maxLines: 2,
              minLines: 1,
              decoration: InputDecoration(
                  labelText: t('One-time code', 'کد یک‌بارمصرف'),
                  counterText: '',
                  hintText: 'XXXX XXXX XXXX …',
                  border: const OutlineInputBorder())),
          const SizedBox(height: 12),
          OutlinedButton(
              onPressed: () => receive(input.text),
              child: Text(t('Use code', 'استفاده از کد'))),
        ] else if (peer != null) ...[
          _Intro('🔐', t('Send to $peer?', 'ارسال به $peer؟'),
              '$counts\n${t('Approve only if you recognize the receiving device. Profiles contain private access details.', 'فقط اگر دستگاه گیرنده را می‌شناسید تأیید کنید. نمایه‌ها شامل اطلاعات دسترسی خصوصی هستند.')}'),
          FilledButton(
              onPressed: () {
                setState(() => busy = true);
                sender?.approve();
              },
              child: Text(t('Approve & send', 'تأیید و ارسال'))),
          TextButton(
              onPressed: () {
                sender?.close();
                Navigator.pop(context, false);
              },
              child: Text(t('Decline', 'رد کردن'))),
        ] else if (sender != null) ...[
          _Intro('🔗', t('Pair your device', 'اتصال دستگاه شما'),
              '$counts\n${t('Open Receive on the other device. Keep this code private.', 'در دستگاه دیگر دریافت را باز کنید. کد را محرمانه نگه دارید.')}'),
          Center(
              child: SegmentedButton<bool>(
                  segments: [
                    ButtonSegment(
                        value: false, label: Text(t('QR code', 'کد QR'))),
                    ButtonSegment(
                        value: true,
                        label: Text(t('One-time code', 'کد یک‌بارمصرف'))),
                  ],
                  showSelectedIcon: false,
                  selected: {manual},
                  onSelectionChanged: (s) =>
                      setState(() => manual = s.single))),
          const SizedBox(height: 16),
          if (manual) ...[
            Text(
                sender!.code.manual
                    .replaceAllMapped(RegExp(r'(.{14}) '), (m) => '${m[1]}\n'),
                textAlign: TextAlign.center,
                textDirection: TextDirection.ltr,
                style: const TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 22,
                    letterSpacing: 1,
                    height: 1.7)),
            TextButton.icon(
                onPressed: () async {
                  final session = sender;
                  if (session == null) return;
                  await copySensitive(session.code.manual);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(t('Code copied', 'کد کپی شد'))));
                  }
                },
                icon: const Icon(Icons.copy_rounded),
                label: Text(t('Copy code', 'کپی کد'))),
          ] else
            Center(
                child: QrImageView(
                    data: sender!.code.qr,
                    size: 224,
                    padding: const EdgeInsets.all(16),
                    backgroundColor: Colors.white)),
          const SizedBox(height: 12),
          Text(
              t('Expires in $remaining s • ${sender!.code.ip.address}',
                  'انقضا پس از $remaining ثانیه • ${sender!.code.ip.address}'),
              textAlign: TextAlign.center),
          TextButton(
              onPressed: () {
                sender?.close();
                Navigator.pop(context, false);
              },
              child: Text(t('Cancel transfer', 'لغو انتقال'))),
        ] else if (addresses.isNotEmpty) ...[
          _Intro(
              '📡',
              t('Choose your network', 'شبکه خود را انتخاب کنید'),
              t('Use the address on the same network as your other device.',
                  'نشانی شبکه مشترک با دستگاه دیگر را انتخاب کنید.')),
          for (final address in addresses)
            _Action(
                Icons.lan_outlined, address.address, '', () => send(address)),
        ] else ...[
          _Intro(
              '🔗',
              t('Link devices', 'اتصال دستگاه‌ها'),
              t('Copy servers and subscriptions once over the same Wi-Fi. Transfers are encrypted and go directly between devices.',
                  'سرورها و اشتراک‌ها را یک‌بار از طریق وای‌فای مشترک کپی کنید. انتقال مستقیم و رمزگذاری شده است.')),
          _Action(
              Icons.upload_rounded,
              t('Send', 'ارسال'),
              t('Show a QR or one-time code for 2 minutes.',
                  'نمایش کد QR یا کد یک‌بارمصرف به مدت ۲ دقیقه.'),
              () => send()),
          _Action(
              Icons.download_rounded,
              t('Receive', 'دریافت'),
              t('Pair with a sender and review profiles.',
                  'اتصال به فرستنده و بررسی نمایه‌ها.'), () {
            if (busy) return;
            setState(() {
              receiving = true;
              error = null;
            });
          }),
        ],
        if (error != null) _Notice(error!),
      ]));
}
