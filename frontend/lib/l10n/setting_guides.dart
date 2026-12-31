import '../models/settings.dart';

/// Shared by both settings screens. Reconnect on Android and the desktop
/// firewall have different behavior, so each has its own guide.
class GuideText {
  final String summary;
  final String recommendation;
  final Map<String, String> examples;
  const GuideText(this.summary, this.recommendation, this.examples);
}

enum SettingGuide {
  mtu(
    GuideText(
      'Your data travels in small chunks called packets. MTU sets the largest packet the VPN can accept at once, from ${AppSettings.mtuMin} to ${AppSettings.mtuMax} bytes.',
      'Start with ${AppSettings.mtuDefault} on Wi-Fi, mobile data or Ethernet. If downloads stall, try 1420, reconnect and repeat the same download.',
      {
        '1420':
            'Leaves room for extra VPN data on a typical network. Try this if small pages load but large files hang.',
        '${AppSettings.mtuMin}':
            'The smallest allowed size. Try it if 1420 still stalls. Smaller packets take more work to move the same file.',
        '5000':
            'Allows packets up to 5000 bytes. Useful for testing a private network set up for large packets.',
        '8000–${AppSettings.mtuMax}':
            'For networks confirmed to carry packets this large. On ordinary connections they may split or get lost. Bigger values do not guarantee higher speeds.',
      },
    ),
    GuideText(
      'داده‌های شما در بخش‌های کوچکی به نام بسته جابه‌جا می‌شوند. MTU حداکثر اندازهٔ هر بسته‌ای را که VPN می‌پذیرد تعیین می‌کند. بازهٔ مجاز از ${AppSettings.mtuMin} تا ${AppSettings.mtuMax} بایت است.',
      'برای وای‌فای، اینترنت همراه یا کابل با ${AppSettings.mtuDefault} شروع کنید. اگر دانلود متوقف می‌شود، 1420 را امتحان کنید، دوباره وصل شوید و همان فایل را دانلود کنید.',
      {
        '1420':
            'برای داده‌های اضافی VPN جا می‌گذارد. اگر صفحات کوچک باز می‌شوند ولی دانلود فایل‌های بزرگ متوقف می‌شود این مقدار را امتحان کنید.',
        '${AppSettings.mtuMin}':
            'کمترین مقدار مجاز است. اگر 1420 جواب نداد امتحان کنید. انتقال یک فایل با بسته‌های کوچک‌تر پردازش بیشتری می‌خواهد.',
        '5000':
            'بسته‌های تا 5000 بایت را مجاز می‌کند. برای آزمایش در شبکهٔ خصوصی با پشتیبانی از بسته‌های بزرگ مناسب است.',
        '8000–${AppSettings.mtuMax}':
            'فقط برای شبکه‌ای که از این اندازه پشتیبانی می‌کند. در شبکهٔ معمولی بسته‌ها ممکن است تکه‌تکه یا گم شوند. مقدار بیشتر سرعت بالاتر را تضمین نمی‌کند.',
      },
    ),
  ),
  routing(
    GuideText(
        'Routing decides which destinations use the VPN. A direct connection uses your regular network.',
        'Choose Global for everyday use. Reconnect after changing modes.', {
      'Global': 'Sends traffic through the VPN by default.',
      'Rules':
          'Keeps local devices like a Wi-Fi printer reachable directly and applies rules to other traffic.',
      'Iran Direct':
          'Connects directly to Iranian sites and local devices. Other sites use the VPN. This conflicts with the kill switch and VPN-only app lists.',
    }),
    GuideText(
        'مسیریابی مشخص می‌کند کدام مقصدها از VPN استفاده کنند. اتصال مستقیم از شبکهٔ عادی شما می‌گذرد.',
        'برای استفادهٔ روزمره «سراسری» را انتخاب کنید. بعد از تغییر حالت دوباره وصل شوید.',
        {
          'سراسری': 'به‌طور پیش‌فرض ترافیک را از VPN عبور می‌دهد.',
          'قوانین':
              'اتصال به دستگاه‌های محلی مثل چاپگر وای‌فای مستقیم است و برای بقیه قوانین اعمال می‌شود.',
          'ایران مستقیم':
              'سایت‌های ایرانی و دستگاه‌های محلی مستقیم و سایر سایت‌ها از VPN استفاده می‌کنند. با قطع اضطراری و حالت «فقط این برنامه‌ها» سازگار نیست.',
        }),
  ),
  tun(
    GuideText(
        'TUN creates a virtual network adapter so Connective can handle traffic from apps across your computer.',
        'Keep TUN on for device-wide coverage or per-app rules. Your system may ask for administrator permission when you connect.',
        {
          'On':
              'A game that ignores system proxy settings can still use the VPN.',
          'Off':
              'Only apps that use the proxy are covered. Other apps can connect directly.',
        }),
    GuideText(
        'TUN یک رابط شبکهٔ مجازی می‌سازد تا کانکتیو ترافیک برنامه‌های رایانه را مدیریت کند.',
        'برای پوشش کل دستگاه یا مسیریابی برنامه‌ها روشن بگذارید. هنگام اتصال ممکن است مجوز مدیر لازم باشد.',
        {
          'روشن':
              'حتی بازی‌ای که تنظیمات پراکسی سیستم را نادیده می‌گیرد می‌تواند از VPN استفاده کند.',
          'خاموش':
              'تنها برنامه‌هایی که از پراکسی استفاده می‌کنند پوشش دارند. بقیه می‌توانند مستقیم وصل شوند.',
        }),
  ),
  dns(
    GuideText(
        'DNS looks up the network address of a name like example.com before your browser opens the site.',
        'Use Proxy-aware for everyday browsing to keep lookups inside the VPN. Iran Direct uses Shecan for Iranian names.',
        {
          'Proxy-aware':
              'Sends ordinary site lookups through the VPN so your local network sees fewer of the names you visit.',
          'System':
              'Uses your device’s DNS settings. This may help with office-only sites, but the network may see the names you look up.',
        }),
    GuideText(
        'DNS پیش از باز شدن یک سایت مثل example.com نشانی شبکهٔ آن را پیدا می‌کند.',
        'برای وب‌گردی روزانه «از طریق پراکسی» را انتخاب کنید تا درخواست‌ها از VPN عبور کنند. در حالت ایران مستقیم برای دامنه‌های ایرانی از شکن استفاده می‌شود.',
        {
          'از طریق پراکسی':
              'درخواست‌های معمول از VPN می‌گذرند تا شبکهٔ محلی نام سایت‌های کمتری را ببیند.',
          'سیستم':
              'از DNS دستگاه استفاده می‌کند. برای سایت‌های داخلی محل کار مفید است ولی شبکه ممکن است نام‌های درخواستی را ببیند.',
        }),
  ),
  killSwitch(
    GuideText(
        'The kill switch uses your computer’s firewall to block connections outside the VPN while protection is active.',
        'Turn it on if you prefer losing internet access to using a direct connection. Turn off split tunneling and Iran Direct first.',
        {
          'On':
              'If the tunnel fails, a download may pause until VPN access returns.',
          'Off':
              'Apps can use your usual internet connection when the VPN goes away.',
        }),
    GuideText(
        'قطع اضطراری هنگام فعال بودن با دیوارهٔ آتش رایانه اتصال‌های خارج از VPN را مسدود می‌کند.',
        'اگر قطع اینترنت را به اتصال مستقیم ترجیح می‌دهید روشن کنید. ابتدا مسیریابی برنامه‌ها و ایران مستقیم را خاموش کنید.',
        {
          'روشن':
              'در صورت اختلال تونل ممکن است دانلود تا بازگشت VPN متوقف شود.',
          'خاموش':
              'با قطع VPN برنامه‌ها می‌توانند از اینترنت عادی استفاده کنند.',
        }),
  ),
  reconnect(
    GuideText(
        'If the server stops responding, Connective keeps the VPN routes in place and tries the same server again.',
        'Enable this to ride out brief drops. Apps and sites set to bypass the VPN still go direct.',
        {
          'Changing networks':
              'When Wi-Fi drops, internet access may pause while the app retries on mobile data.',
          'If the VPN stops':
              'For protection even then, turn on Always-on VPN and Block connections without VPN in Android settings.',
        }),
    GuideText(
        'اگر سرور پاسخ ندهد، کانکتیو مسیرهای VPN را نگه می‌دارد و اتصال به همان سرور را دوباره امتحان می‌کند.',
        'برای قطعی‌های کوتاه روشن کنید. برنامه‌ها و سایت‌های مستثنا همچنان مستقیم وصل می‌شوند.',
        {
          'تغییر شبکه':
              'وقتی وای‌فای قطع می‌شود، اینترنت ممکن است تا اتصال دوباره از طریق دادهٔ همراه متوقف شود.',
          'توقف VPN':
              'برای محافظت در این حالت هم، در تنظیمات اندروید «VPN همیشه روشن» و «مسدود کردن اتصال‌های بدون VPN» را فعال کنید.',
        }),
  ),
  split(
    GuideText(
        'Split tunneling lets you choose which apps use the VPN. Apps that go direct use your regular network and IP address.',
        'Leave it off unless specific apps need a different route. Reconnect after editing the list. Split tunneling conflicts with the kill switch.',
        {
          'Bypass VPN':
              'Select a banking app to let it connect directly while your browser uses the VPN.',
          'Only these apps':
              'Select just your browser. Other apps go direct. Choose at least one app and turn off Iran Direct.',
        }),
    GuideText(
        'مسیریابی برنامه‌ها تعیین می‌کند کدام برنامه‌ها از VPN استفاده کنند. برنامه‌های مستقیم از شبکه و IP عادی شما استفاده می‌کنند.',
        'اگر برنامه‌ای مسیر متفاوت نمی‌خواهد، خاموش بگذارید. پس از تغییر فهرست دوباره وصل شوید. این قابلیت با قطع اضطراری سازگار نیست.',
        {
          'اتصال مستقیم':
              'برنامهٔ بانک را انتخاب کنید تا مستقیم وصل شود و مرورگر از VPN استفاده کند.',
          'فقط این برنامه‌ها':
              'فقط مرورگر را انتخاب کنید تا بقیه مستقیم وصل شوند. دست‌کم یک برنامه انتخاب و ایران مستقیم را خاموش کنید.',
        }),
  ),
  port(
    GuideText(
        'A port is the number apps use to find Connective’s proxy on this computer. Both HTTP and SOCKS5 use this number.',
        'Keep 10808 unless another app already uses it. After a change, reconnect and update any apps you configured manually.',
        {
          '10808':
              'For a browser with manual proxy settings, enter 127.0.0.1 as the host and 10808 as the port.',
          '10809':
              'An alternative if it is free. A different port does not make downloads faster.',
        }),
    GuideText(
        'درگاه شماره‌ای است که برنامه‌ها برای پیدا کردن پراکسی کانکتیو روی رایانه استفاده می‌کنند. HTTP و SOCKS5 هر دو از همین شماره استفاده می‌کنند.',
        '10808 را نگه دارید مگر اینکه برنامه‌ای دیگر آن را اشغال کرده باشد. پس از تغییر دوباره وصل شوید و تنظیمات دستی برنامه‌ها را به‌روز کنید.',
        {
          '10808':
              'در تنظیمات دستی پراکسی مرورگر، میزبان را 127.0.0.1 و درگاه را 10808 بگذارید.',
          '10809':
              'اگر آزاد باشد جایگزین مناسبی است. تغییر درگاه سرعت دانلود را بیشتر نمی‌کند.',
        }),
  ),
  lan(
    GuideText(
        'LAN means your local network. This lets other devices that can reach your computer use its proxy.',
        'Keep this off unless you want to share your connection on a trusted network.',
        {
          'At home':
              'Turn it on to let a tablet on the same Wi-Fi use the proxy with your computer’s local address and mixed port.',
          'Public Wi-Fi': 'Leave it off so other guests cannot use your proxy.',
        }),
    GuideText(
        'LAN همان شبکهٔ محلی است. این گزینه به دستگاه‌هایی که به رایانهٔ شما دسترسی دارند اجازهٔ استفاده از پراکسی آن را می‌دهد.',
        'خاموش بگذارید مگر اینکه بخواهید اتصال را در شبکه‌ای قابل اعتماد به اشتراک بگذارید.',
        {
          'خانه':
              'با روشن کردن این گزینه می‌توانید در تبلت متصل به همان وای‌فای نشانی محلی رایانه و درگاه مشترک آن را وارد کنید.',
          'وای‌فای عمومی':
              'خاموش بگذارید تا مهمانان دیگر از پراکسی شما استفاده نکنند.',
        }),
  ),
  delay(
    GuideText(
        'Connective requests this small test page through each server and measures how long it takes to respond.',
        'Compare servers using the same address and network. Lower delay generally feels quicker for calls and browsing.',
        {
          '80 ms vs 300 ms':
              'The first server answered sooner. Either one could still be faster for a large download.',
          'All tests time out':
              'The test page itself may be unavailable. Try opening a familiar site before switching servers.',
        }),
    GuideText(
        'کانکتیو این صفحهٔ کوچک را از طریق هر سرور درخواست می‌کند و زمان پاسخ را می‌سنجد.',
        'سرورها را با همان نشانی و شبکه مقایسه کنید. تأخیر کمتر معمولاً تماس و وب‌گردی را روان‌تر می‌کند.',
        {
          '۸۰ یا ۳۰۰ میلی‌ثانیه':
              'سرور اول زودتر پاسخ داده است. برای دانلود فایل بزرگ هر کدام ممکن است سریع‌تر باشد.',
          'هیچ سروری پاسخ نمی‌دهد':
              'شاید خود صفحهٔ آزمایش در دسترس نباشد. پیش از تغییر سرور سایت آشنایی را باز کنید.',
        }),
  ),
  flush(
    GuideText(
        'Connective remembers recent website addresses in a DNS cache. Flushing reconnects the VPN and clears those saved lookups.',
        'Try this while connected if one site keeps failing after an address change. Wait until calls and downloads finish.',
        {
          'A site moved':
              'Your next visit asks for its current address instead of reusing an old one.',
          'Everything works':
              'Leave the cache alone. Saved lookups help sites open faster.',
        }),
    GuideText(
        'کانکتیو نشانی‌های اخیر سایت‌ها را در حافظهٔ DNS نگه می‌دارد. با پاک‌سازی، VPN دوباره وصل و این نشانی‌ها پاک می‌شوند.',
        'اگر سایتی پس از تغییر نشانی باز نمی‌شود، هنگام اتصال امتحان کنید. صبر کنید تماس‌ها و دانلودها تمام شوند.',
        {
          'تغییر نشانی سایت': 'در بازدید بعدی نشانی فعلی درخواست می‌شود.',
          'همه چیز درست است':
              'حافظه را پاک نکنید. نشانی‌های ذخیره‌شده به باز شدن سریع‌تر سایت‌ها کمک می‌کنند.',
        }),
  ),
  channel(
    GuideText(
        'The channel determines which versions Connective offers when it checks for updates.',
        'Choose Stable for everyday use.', {
      'Stable': 'Get tested releases and fixes on the regular schedule.',
      'Beta':
          'Try upcoming features sooner if you can tolerate occasional bugs.',
    }),
    GuideText(
        'کانال تعیین می‌کند هنگام بررسی به‌روزرسانی کدام نسخه‌ها پیشنهاد شوند.',
        'برای استفادهٔ روزمره «پایدار» را انتخاب کنید.', {
      'پایدار':
          'نسخه‌ها و اصلاحات آزمایش‌شده را طبق برنامهٔ معمول دریافت می‌کنید.',
      'آزمایشی':
          'اگر با اشکال‌های گاه‌به‌گاه مشکلی ندارید، امکانات آینده را زودتر امتحان کنید.',
    }),
  ),
  sync(
    GuideText(
        'A subscription is a server list from your provider. Auto-sync periodically checks for changes to that list and your remaining data.',
        'Keep it on if you use a subscription. It does not renew a paid plan.',
        {
          'On':
              'If your provider replaces a server, the next refresh can bring in its new address.',
          'Off':
              'Refresh subscriptions manually when your provider changes the list.',
        }),
    GuideText(
        'اشتراک فهرست سرورهای ارائه‌دهندهٔ شماست. همگام‌سازی خودکار تغییرات فهرست و حجم باقی‌مانده را دوره‌ای بررسی می‌کند.',
        'اگر اشتراک دارید روشن بگذارید. این قابلیت اشتراک پولی را تمدید نمی‌کند.',
        {
          'روشن':
              'اگر ارائه‌دهنده سروری را جایگزین کند، نشانی جدید در به‌روزرسانی بعدی دریافت می‌شود.',
          'خاموش':
              'وقتی ارائه‌دهنده فهرست را تغییر داد، اشتراک‌ها را دستی به‌روز کنید.',
        }),
  ),
  domains(
    GuideText(
        'A domain rule tells Connective how to reach a site and its subdomains. App exclusions take priority, then the first matching rule wins.',
        'Preview the address and app first. Add a rule only if the saved route needs an exception, then reconnect.',
        {
          'VPN': 'A VPN rule for example.com also covers mail.example.com.',
          'Direct':
              'A direct rule for shop.example.com lets just that part of the site use your regular network. Put the more specific rule first.',
        }),
    GuideText(
        'قانون دامنه مسیر یک سایت و زیردامنه‌هایش را تعیین می‌کند. استثنای برنامه اولویت دارد و پس از آن اولین قانون منطبق اعمال می‌شود.',
        'ابتدا مسیر را با نشانی و برنامهٔ مورد نظر بررسی کنید. فقط در صورت نیاز به استثنا قانون اضافه کنید و دوباره وصل شوید.',
        {
          'VPN': 'قانون VPN برای example.com شامل mail.example.com هم می‌شود.',
          'مستقیم':
              'با قانون مستقیم برای shop.example.com فقط آن بخش از سایت از شبکهٔ عادی استفاده می‌کند. قانون دقیق‌تر را در ابتدای فهرست بگذارید.',
        }),
  ),
  profiles(
    GuideText(
        'A profile remembers routing, DNS, MTU and server sorting for a network type. One Wi-Fi profile applies to every Wi-Fi network.',
        'Save a profile only when you want different settings on different network types. Routing changes take effect on the next connection.',
        {
          'Mobile data': 'Block download tests to save your data allowance.',
          'Wi-Fi':
              'Enable automatic connection to your selected server when switching to Wi-Fi, including public hotspots.',
        }),
    GuideText(
        'نمایه تنظیمات مسیریابی، DNS، MTU و ترتیب سرورها را برای یک نوع شبکه ذخیره می‌کند. یک نمایهٔ وای‌فای برای همهٔ شبکه‌های وای‌فای است.',
        'فقط اگر برای انواع مختلف شبکه تنظیمات متفاوت می‌خواهید نمایه ذخیره کنید. تغییر مسیر در اتصال بعدی اعمال می‌شود.',
        {
          'دادهٔ همراه': 'برای کاهش مصرف اینترنت، آزمون دانلود را مسدود کنید.',
          'وای‌فای':
              'هنگام تغییر شبکه به وای‌فای، از جمله شبکه‌های عمومی، اتصال خودکار به سرور انتخاب‌شده را فعال کنید.',
        }),
  ),
  logRetention(
    GuideText(
        'Connective keeps recent diagnostic messages to help explain connection problems. This setting controls how much is kept on disk.',
        'Use 1 MiB for the most troubleshooting history. Older entries are removed as the file fills up.',
        {
          '128 KiB':
              'Keeps roughly one eighth as much log data, so you have less history to review.',
          'Session only':
              'Deletes the saved log file and keeps new messages in memory until the background service stops.',
        }),
    GuideText(
        'کانکتیو برای عیب‌یابی اتصال پیام‌های اخیر را نگه می‌دارد. این گزینه حجم ذخیره‌شده روی دیسک را مشخص می‌کند.',
        'برای بیشترین سابقهٔ عیب‌یابی ۱ مگابایت را انتخاب کنید. با پر شدن پرونده، پیام‌های قدیمی‌تر حذف می‌شوند.',
        {
          '128 KiB':
              'حدود یک هشتم داده را نگه می‌دارد و سابقهٔ کمتری برای بررسی می‌ماند.',
          'فقط نشست جاری':
              'پروندهٔ گزارش ذخیره‌شده را حذف می‌کند. پیام‌های جدید فقط تا توقف سرویس پس‌زمینه در حافظه می‌مانند.',
        }),
  ),
  sudo(
    GuideText(
        'Linux can ask for administrator permission through sudo when Connective sets up the VPN. This option saves the password in your desktop keyring.',
        'Leave this off on a shared computer. Enable it only if you trust your desktop account and want fewer prompts.',
        {
          'Off': 'Enter your password when Linux asks for permission.',
          'On':
              'Connective can reuse the saved password across sessions. Choose Delete to remove it.',
        }),
    GuideText(
        'لینوکس ممکن است برای راه‌اندازی VPN از طریق sudo مجوز مدیر بخواهد. این گزینه گذرواژه را در دسته‌کلید میزکار ذخیره می‌کند.',
        'در رایانهٔ مشترک خاموش بگذارید. فقط اگر به حساب خود اطمینان دارید و درخواست کمتر می‌خواهید روشن کنید.',
        {
          'خاموش': 'وقتی لینوکس مجوز خواست، گذرواژه را وارد کنید.',
          'روشن':
              'کانکتیو می‌تواند در نشست‌های بعدی از گذرواژهٔ ذخیره‌شده استفاده کند. برای پاک کردن آن «حذف» را بزنید.',
        }),
  );

  const SettingGuide(this.en, this.fa);
  final GuideText en;
  final GuideText fa;
}
