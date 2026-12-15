import 'package:flutter/material.dart';

/// Paired foreground colors for light and dark surfaces. Blue uses the
/// original empty preference so existing installations keep their palette.
enum AppAccent {
  blue('', Color(0xff215ed6), Color(0xff88b6ff)),
  violet('violet', Color(0xff6941c6), Color(0xffc4a7ff)),
  rose('rose', Color(0xffb42364), Color(0xffff9fca)),
  orange('orange', Color(0xffb43e12), Color(0xffffab91)),
  amber('amber', Color(0xff905500), Color(0xffffcf70)),
  lime('lime', Color(0xff476811), Color(0xffb9df78)),
  teal('teal', Color(0xff006c63), Color(0xff80cbc4)),
  cyan('cyan', Color(0xff036783), Color(0xff6ddaf6));

  const AppAccent(this.key, this.light, this.dark);
  final String key;
  final Color light, dark;
  Color color(Brightness brightness) =>
      brightness == Brightness.dark ? dark : light;
  static AppAccent fromKey(String key) =>
      values.firstWhere((e) => e.key == key, orElse: () => blue);
}
