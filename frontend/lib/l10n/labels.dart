import 'package:flutter/widgets.dart';

/// Shared captions used by both the compact and desktop controls. Only pass
/// UI labels here, never provider names, log content or user input.
String localized(BuildContext context, String label) {
  if (Localizations.localeOf(context).languageCode != 'fa') return label;
  final translated = _fa[label];
  if (translated != null) return translated;
  if (RegExp(r'^\d+ servers\b').hasMatch(label)) {
    return label
        .replaceFirst('servers', 'سرور')
        .replaceFirst('Expires', 'انقضا');
  }
  if (label.startsWith('Last delay ')) {
    return label.replaceFirst('Last delay ', 'آخرین تأخیر ');
  }
  if (label.startsWith('Test endpoint replied · ')) {
    return label.replaceFirst('Test endpoint replied', 'پاسخ مقصد آزمایش');
  }
  if (label.startsWith('Direct · ')) {
    return label.replaceFirst('Direct', 'مستقیم');
  }
  return label;
}

const _fa = {
  'Recommended': 'پیشنهاد ما',
  'Examples': 'مثال‌ها',
  'Undo': 'واگرد',
  'Redo': 'انجام دوباره',
  'Dashboard layout': 'چیدمان داشبورد',
  'Balanced': 'متعادل',
  'Servers first': 'اول سرورها',
  'Traffic first': 'اول ترافیک',
  'Minimal': 'ساده',
  'Show panel': 'نمایش پنل',
  'Hide panel': 'پنهان کردن پنل',
  'Make narrower': 'باریک‌تر',
  'Make wider': 'پهن‌تر',
  'Move earlier': 'انتقال به قبل',
  'Move later': 'انتقال به بعد',
  'Panel height': 'ارتفاع پنل',
  'col': 'ستون',
  'Accent color': 'رنگ اصلی',
  'blue': 'آبی',
  'rose': 'صورتی',
  'amber': 'کهربایی',
  'lime': 'سبز لیمویی',
  'cyan': 'آبی فیروزه‌ای',
  'Connection button': 'دکمهٔ اتصال',
  'Robot': 'ربات',
  'Power': 'روشن و خاموش',
  'Shield': 'سپر',
  'Server spacing': 'فاصلهٔ سرورها',
  'Compact': 'فشرده',
  'Standard': 'معمولی',
  'Roomy': 'باز',
  'Reduce motion': 'کاهش حرکت',
  'Show traffic and time': 'نمایش ترافیک و زمان',
  'Dashboard appearance': 'ظاهر داشبورد',
  'Accent color, connection button and server spacing':
      'رنگ اصلی، دکمهٔ اتصال و فاصلهٔ سرورها',
  'Drag a title to move a panel or its corner to resize.':
      'عنوان پنل را برای جابه‌جایی و گوشهٔ آن را برای تغییر اندازه بکشید.',
  'Dashboard': 'داشبورد',
  'Routing': 'مسیریابی',
  'Settings': 'تنظیمات',
  'Logs': 'گزارش‌ها',
  'Connection': 'اتصال',
  'Live Traffic': 'ترافیک زنده',
  'Servers': 'سرورها',
  'Manual servers': 'سرورهای دستی',
  'Connected': 'متصل',
  'Disconnected': 'قطع شده',
  'Connecting…': 'در حال اتصال…',
  'Reconnecting…': 'در حال اتصال مجدد…',
  'Disconnecting…': 'در حال قطع اتصال…',
  'Cancel': 'لغو',
  'Connect': 'اتصال',
  'Disconnect': 'قطع اتصال',
  'Switch': 'تغییر',
  'Offline': 'آفلاین',
  'Test delay': 'آزمایش تأخیر',
  'Refresh subscriptions': 'به‌روزرسانی اشتراک‌ها',
  'General & Startup': 'عمومی و راه‌اندازی',
  'Appearance': 'ظاهر',
  'App theme': 'پوسته برنامه',
  'Launch on system startup': 'اجرا هنگام راه‌اندازی سیستم',
  'Auto-connect on launch': 'اتصال خودکار هنگام اجرا',
  'Minimize to system tray': 'کوچک کردن در سینی سیستم',
  'Notifications': 'اعلان‌ها',
  'Start Connective automatically when you sign in':
      'اجرای خودکار برنامه هنگام ورود به سیستم',
  'Keep running when minimized or closed. Use the tray menu to restore or exit.':
      'پس از بستن پنجره فعال بماند. از منوی سینی سیستم برای باز کردن یا خروج استفاده کنید.',
  'Notify when the VPN connects or disconnects': 'اعلان هنگام اتصال یا قطع VPN',
  'Android VPN & notifications': 'VPN اندروید و اعلان‌ها',
  'Proxy Core & Ports': 'هسته و درگاه‌های پراکسی',
  'Mixed SOCKS5 / HTTP port': 'درگاه مشترک SOCKS5 و HTTP',
  'Allow LAN connections': 'اجازه اتصال از شبکه محلی',
  'Real delay test URL': 'نشانی آزمایش تأخیر واقعی',
  'Local inbound port for system proxy & CLI tools':
      'درگاه محلی برای پراکسی سیستم و خط فرمان',
  'Bind local inbound to 0.0.0.0 for devices on Wi-Fi':
      'دسترسی دستگاه‌های وای‌فای از طریق 0.0.0.0',
  'Requested through each server configuration':
      'درخواست از طریق پیکربندی هر سرور ارسال می‌شود',
  'Subscriptions & Updates': 'اشتراک‌ها و به‌روزرسانی‌ها',
  'Active profile': 'نمایه فعال',
  'Auto-sync subscription': 'همگام‌سازی خودکار اشتراک',
  'Refresh server list and quota every 24 hours':
      'به‌روزرسانی سرورها و سهمیه هر ۲۴ ساعت',
  'Check for app updates': 'بررسی به‌روزرسانی برنامه',
  'Update channel': 'کانال به‌روزرسانی',
  'Flush DNS cache': 'پاک کردن حافظه DNS',
  'Reconnects the tunnel to clear resolver state (brief drop)':
      'اتصال دوباره برای پاک کردن حافظه DNS (قطع کوتاه)',
  'Reset all settings': 'بازنشانی همه تنظیمات',
  'Restore default ports, routing, and dashboard layout':
      'بازیابی پیش‌فرض درگاه‌ها، مسیریابی و چیدمان داشبورد',
  'Routing mode': 'حالت مسیریابی',
  'Global': 'سراسری',
  'Rules': 'قوانین',
  'Iran Direct': 'ایران مستقیم',
  'Enable TUN': 'فعال‌سازی TUN',
  'Interface MTU': 'مقدار MTU رابط',
  'Proxy-aware': 'از طریق پراکسی',
  'System': 'سیستم',
  'Kill switch': 'قطع اضطراری',
  'Split tunneling': 'مسیریابی برنامه‌ها',
  'Off': 'خاموش',
  'Bypass VPN for these apps': 'اتصال مستقیم این برنامه‌ها',
  'Only these apps use VPN': 'اتصال VPN فقط برای این برنامه‌ها',
  'Almost everything goes through the proxy':
      'تقریباً تمام ترافیک از پراکسی عبور می‌کند',
  'Route IPv4 and IPv6 through the VPN by default':
      'مسیریابی پیش‌فرض IPv4 و IPv6 از طریق VPN',
  'Bypass LAN/private, route the rest by rule':
      'شبکه محلی و خصوصی مستقیم، سایر ترافیک طبق قوانین',
  'Iranian sites direct (Shecan DNS), rest via VPN':
      'سایت‌های ایرانی مستقیم با DNS شکن، بقیه از VPN',
  'Capture device traffic (needs elevation on connect)':
      'هدایت ترافیک دستگاه (نیازمند مجوز مدیر هنگام اتصال)',
  'Lower it if large packets misbehave':
      'در صورت اختلال بسته‌های بزرگ، مقدار را کاهش دهید',
  'DNS through the proxy (anti-leak)': 'درخواست‌های DNS از طریق پراکسی',
  'Lookups go through the tunnel (anti-leak)':
      'درخواست‌های DNS از تونل عبور می‌کنند',
  'Use the network resolver directly': 'استفاده مستقیم از DNS شبکه',
  'Leave the OS resolver alone': 'استفاده از DNS سیستم‌عامل',
  'Block non-tunnel egress (nftables, needs elevation)':
      'مسدود کردن ترافیک خارج از تونل (نیازمند مجوز مدیر)',
  'Everything follows the routing mode':
      'همه برنامه‌ها از حالت مسیریابی پیروی می‌کنند',
  'Everything follows the routing mode above':
      'همه برنامه‌ها از حالت مسیریابی بالا پیروی می‌کنند',
  'Listed apps connect directly, rest uses the VPN':
      'برنامه‌های فهرست مستقیم، بقیه از VPN',
  'Listed apps use the VPN, rest connects directly':
      'برنامه‌های فهرست از VPN، بقیه مستقیم',
  'Network': 'شبکه',
  'Diagnostics & Logs': 'عیب‌یابی و گزارش‌ها',
  'App updates': 'به‌روزرسانی برنامه',
  'App version': 'نسخه برنامه',
  'Release channel': 'کانال انتشار',
  'Stable': 'پایدار',
  'Beta': 'آزمایشی',
  'Automatic updates': 'به‌روزرسانی خودکار',
  'Auto-check on Wi-Fi': 'بررسی خودکار در وای‌فای',
  'Auto-sync subscriptions': 'همگام‌سازی خودکار اشتراک‌ها',
  'Maintenance': 'نگهداری',
  'Export config': 'صدور پیکربندی',
  'Close app': 'خروج از برنامه',
  'Close': 'بستن',
  'Recommended tested releases and core patches':
      'نسخه‌های آزمایش‌شده و اصلاحات هسته',
  'Early access builds and singbox previews': 'نسخه‌های اولیه و پیش‌نمایش هسته',
  'Check for app and core updates in background':
      'بررسی به‌روزرسانی برنامه و هسته در پس‌زمینه',
  'Refresh server list and quota every 12 hours':
      'به‌روزرسانی سرورها و سهمیه هر ۱۲ ساعت',
  'Restart the tunnel to clear local resolver entries':
      'اتصال مجدد برای پاک کردن حافظه محلی DNS',
  'Copy active profile and routing rules to clipboard':
      'کپی نمایه فعال و قوانین مسیریابی در کلیپ‌بورد',
  'Disconnect and stop the app completely': 'قطع ارتباط و توقف کامل برنامه',
  'Refresh': 'به‌روزرسانی',
  'Reset': 'بازنشانی',
  'Clear': 'پاک کردن',
  'Copy': 'کپی',
  'Add': 'افزودن',
  'Done': 'انجام شد',
  'Save': 'ذخیره',
  'Delete': 'حذف',
  'Check now': 'بررسی اکنون',
  'all': 'همه',
  'healthy': 'سالم',
  'favorites': 'علاقه‌مندی‌ها',
  'fastest': 'سریع‌ترین',
  'recent': 'اخیر',
  'unknown': 'نامشخص',
  'degraded': 'ضعیف',
  'unhealthy': 'ناسالم',
  'connected': 'متصل',
  'disconnected': 'قطع شده',
  'connecting': 'در حال اتصال',
  'error': 'خطا',
  'disconnecting': 'در حال قطع اتصال',
  'reconnecting': 'در حال اتصال مجدد',
  'VPN service': 'سرویس VPN',
  'VPN data path': 'مسیر داده VPN',
  'Server': 'سرور',
  'Subscription': 'اشتراک',
  'System DNS': 'DNS سیستم',
  'Device HTTP': 'HTTP دستگاه',
  'No delay measurement': 'تأخیر اندازه‌گیری نشده',
  'No reported issue': 'مشکلی گزارش نشده است',
  'No subscription selected': 'اشتراکی انتخاب نشده است',
  'Select a server': 'سروری را انتخاب کنید',
  'Test traffic passed': 'عبور ترافیک تأیید شد',
  'Available · No verified connection': 'در دسترس است · اتصال تأیید نشده',
  'Check unavailable': 'بررسی در دسترس نیست',
  'Enabled in settings': 'در تنظیمات فعال است',
  'Proxy only': 'فقط پراکسی',
  'VPN · Default route': 'VPN · مسیر پیش‌فرض',
  'Direct · App bypass': 'مستقیم · استثنای برنامه',
  'Direct · Local address': 'مستقیم · نشانی محلی',
  'Direct · Private address': 'مستقیم · نشانی خصوصی',
  'Enter a domain or IP for the destination rule.':
      'دامنه یا نشانی آی‌پی مقصد را وارد کنید.',
  'Customize': 'شخصی\u200cسازی',
  'Retry': 'تلاش مجدد',
  'Reconnect': 'اتصال مجدد',
  'Backend unavailable — showing last known state.':
      'سرویس در دسترس نیست. آخرین وضعیت نمایش داده می\u200cشود.',
  'Routing changes are saved but not active yet — reconnect to apply them.':
      'تغییرات مسیریابی ذخیره شد. برای اعمال دوباره متصل شوید.',
  'Download': 'دانلود',
  'Upload': 'آپلود',
  'Uptime': 'مدت اتصال',
  'Live': 'زنده',
  'Paused': 'متوقف',
  'ACTIVE': 'فعال',
  'No servers in this subscription yet': 'این اشتراک هنوز سروری ندارد',
  'Update subscription': 'به\u200cروزرسانی اشتراک',
  'Delete subscription': 'حذف اشتراک',
  'Delete subscription?': 'اشتراک حذف شود؟',
  'Every server it brought in goes with it':
      'تمام سرورهای این اشتراک هم حذف می\u200cشوند',
  'Add subscription': 'افزودن اشتراک',
  'Edit subscription': 'ویرایش اشتراک',
  'Enabled': 'فعال',
  'Subscription URL': 'نشانی اشتراک',
  'Subscription URL (https://…)': 'نشانی اشتراک (https://…)',
  'Disabled subscriptions are skipped on update':
      'اشتراک غیرفعال به\u200cروزرسانی نمی\u200cشود',
  'e.g. Germany Servers': 'مثلاً سرورهای آلمان',
  'Add server': 'افزودن سرور',
  'Edit server': 'ویرایش سرور',
  'Point Connective at a single endpoint': 'مشخصات سرور را وارد کنید',
  'Name': 'نام',
  'Address': 'نشانی',
  'Port': 'درگاه',
  'Protocol': 'پروتکل',
  'Transport': 'انتقال',
  'Security': 'امنیت',
  'Authentication & TLS details': 'احراز هویت و جزئیات TLS',
  'Password': 'گذرواژه',
  'Import server': 'وارد کردن سرور',
  'Import': 'وارد کردن',
  'Paste a share link — Connective parses the rest':
      'پیوند اشتراک\u200cگذاری را وارد کنید',
  'Filter logs': 'فیلتر گزارش\u200cها',
  'Copy logs': 'کپی گزارش\u200cها',
  'Refresh logs': 'به\u200cروزرسانی گزارش\u200cها',
  'Clear logs': 'پاک کردن گزارش\u200cها',
  'Log buffer cleared': 'گزارش\u200cها پاک شدند',
  'Time': 'زمان',
  'Level': 'سطح',
  'Message': 'پیام',
  'All': 'همه',
  'Info': 'اطلاعات',
  'Warn': 'هشدار',
  'Error': 'خطا',
  'Secrets are redacted before they reach this view.':
      'اطلاعات محرمانه پیش از نمایش حذف می\u200cشوند.',
  'Reconnect on drop': 'اتصال دوباره پس از قطع',
  'Keep VPN routes active and retry the same server if the connection drops. Internet access may pause until you reconnect or disconnect.':
      'در صورت قطع ارتباط مسیرهای VPN را فعال نگه دارید و دوباره به همین سرور متصل شوید. دسترسی به اینترنت ممکن است تا اتصال مجدد یا قطع دستی متوقف شود.',
  'For full coverage, choose Global, Proxy-aware DNS and Split tunneling Off. Reconnect after changes. To block traffic if the VPN stops, enable Always-on VPN and Block connections without VPN in Android settings.':
      'برای پوشش کامل، حالت سراسری، DNS از طریق پراکسی و مسیریابی برنامه\u200cها را روی خاموش بگذارید. پس از تغییرات دوباره متصل شوید. برای جلوگیری از عبور ترافیک در صورت قطع، VPN همیشگی و مسدود کردن اتصال بدون VPN را در تنظیمات اندروید فعال کنید.',
  'Open Android VPN settings': 'تنظیمات VPN اندروید',
  'Choose apps': 'انتخاب برنامه\u200cها',
  'No apps selected': 'برنامه\u200cای انتخاب نشده',
  '1280–9000 · default 1500': '۱۲۸۰ تا ۹۰۰۰ · پیش\u200cفرض ۱۵۰۰',
  'Presets': 'مقادیر آماده',
  'Session logs': 'گزارش نشست',
  'Updates & Check for updates': 'بررسی به\u200cروزرسانی\u200cها',
  'No log entries yet': 'هنوز گزارشی ثبت نشده است',
  'Nothing to import': 'موردی برای وارد کردن نیست',
  'Down': 'دانلود',
  'Up': 'آپلود',
  'Add subscription URL': 'افزودن نشانی اشتراک',
  'Paste subscription URL or vless:// link':
      'نشانی اشتراک یا پیوند VLESS را بچسبانید',
  'Manual node input': 'ورود دستی سرور',
  'Cancelling…': 'در حال لغو…',
  'Config imported': 'پیکربندی وارد شد',
  'Imported config from clipboard': 'پیکربندی از کلیپ\u200cبورد وارد شد',
  'No server to copy yet': 'سروری برای کپی وجود ندارد',
  'Could not export that server': 'صدور سرور ممکن نشد',
  'Config JSON copied': 'پیکربندی JSON کپی شد',
  'Subscriptions updated': 'اشتراک\u200cها به\u200cروز شدند',
  'Test failed': 'آزمایش ناموفق',
  'Default': 'پیش\u200cفرض',
  'teal': 'فیروزه\u200cای',
  'orange': 'نارنجی',
  'violet': 'بنفش',
  'Test failed · Check the server or reconnect':
      'آزمایش ناموفق بود · سرور را بررسی کنید یا دوباره متصل شوید',
  'Unavailable · Restart Connective':
      'در دسترس نیست · کانکتیو را دوباره اجرا کنید',
  'Unreachable at last test · Test again':
      'سرور در آخرین آزمایش در دسترس نبود · دوباره آزمایش کنید',
  'Refresh failed · Update subscription':
      'به\u200cروزرسانی ناموفق بود · اشتراک را به\u200cروز کنید',
  'Expired · Renew plan': 'منقضی شده · طرح را تمدید کنید',
  'Quota used · Renew plan': 'سهمیه تمام شده · طرح را تمدید کنید',
  'Reconnect to apply changes': 'برای اعمال تغییرات دوباره متصل شوید',
  'Another tunnel detected': 'تونل دیگری شناسایی شد',
  'No address · Review DNS settings':
      'نشانی یافت نشد · تنظیمات DNS را بررسی کنید',
  'Resolved test host': 'نشانی میزبان آزمایش دریافت شد',
  'Lookup failed · Review DNS settings':
      'نشانی پیدا نشد · تنظیمات DNS را بررسی کنید',
  'No response · Check the network and test URL':
      'پاسخی دریافت نشد · شبکه و نشانی آزمایش را بررسی کنید',
  'Direct · Outside the app list': 'مستقیم · خارج از فهرست برنامه\u200cها',
  'VPN · App list': 'VPN · فهرست برنامه\u200cها',
  'Choose an app to check app-only routing.':
      'برای بررسی مسیریابی برنامه\u200cای انتخاب کنید.',
  'Direct expected · Iranian domain': 'احتمالاً مستقیم · دامنه ایرانی',
  'Iran Direct · The live domain and IP lists decide this route.':
      'ایران مستقیم · مسیر به فهرست جاری دامنه\u200cها و نشانی\u200cهای آی\u200cپی بستگی دارد.',
  'global': 'سراسری',
  'rules': 'قوانین',
  'iran-direct': 'ایران مستقیم',
  'wifi': 'وای\u200cفای',
  'ethernet': 'اترنت',
  'mobile': 'داده همراه',
  'none': 'بدون شبکه',
};
