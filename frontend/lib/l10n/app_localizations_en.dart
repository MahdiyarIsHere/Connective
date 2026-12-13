// ignore: unused_import
import 'package:intl/intl.dart' as intl;
import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get settingsTitle => 'Settings';

  @override
  String get updatesTitle => 'Updates';

  @override
  String get dashboardTitle => 'Dashboard';

  @override
  String get realDelay => 'Real delay test';

  @override
  String get downloadSpeed => 'Download speed test';

  @override
  String get downloadLimit => 'Up to 10 MB per server';

  @override
  String get stopTests => 'Stop tests';

  @override
  String get serverTests => 'Server tests';

  @override
  String get protectedBadge => 'Protected';

  @override
  String get notProtectedBadge => 'Not protected';

  @override
  String get statusDisconnected => 'Disconnected';

  @override
  String get statusLoading => 'Loading…';

  @override
  String get statusConnected => 'Connected';

  @override
  String get statusConnecting => 'Connecting…';

  @override
  String get statusReconnecting => 'Reconnecting…';

  @override
  String get statusDisconnecting => 'Disconnecting…';
}
