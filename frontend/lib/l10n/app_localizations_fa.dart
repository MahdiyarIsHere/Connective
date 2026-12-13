// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Persian (`fa`).
class AppLocalizationsFa extends AppLocalizations {
  AppLocalizationsFa([String locale = 'fa']) : super(locale);

  @override
  String get settingsTitle => 'تنظیمات';

  @override
  String get updatesTitle => 'به‌روزرسانی‌ها';

  @override
  String get dashboardTitle => 'داشبورد';

  @override
  String get realDelay => 'آزمایش تأخیر واقعی';

  @override
  String get downloadSpeed => 'آزمایش سرعت دانلود';

  @override
  String get downloadLimit => 'حداکثر ۱۰ مگابایت برای هر سرور';

  @override
  String get stopTests => 'توقف آزمایش‌ها';

  @override
  String get serverTests => 'آزمایش سرورها';

  @override
  String get protectedBadge => 'محافظت‌شده';

  @override
  String get notProtectedBadge => 'بدون محافظت';

  @override
  String get statusDisconnected => 'قطع شده';

  @override
  String get statusLoading => 'در حال بارگذاری…';

  @override
  String get statusConnected => 'متصل است';

  @override
  String get statusConnecting => 'در حال اتصال…';

  @override
  String get statusReconnecting => 'در حال اتصال مجدد…';

  @override
  String get statusDisconnecting => 'در حال قطع اتصال…';
}
