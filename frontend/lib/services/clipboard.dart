import 'dart:async';
import 'package:flutter/services.dart';

Timer? _clear;
Future<void> copySensitive(String text) async {
  await Clipboard.setData(ClipboardData(text: text));
  _clear?.cancel();
  _clear = Timer(const Duration(seconds: 60), () async {
    try {
      if ((await Clipboard.getData('text/plain'))?.text == text) {
        await Clipboard.setData(const ClipboardData(text: ''));
      }
    } on PlatformException {
      /* Android restricts clipboard access in background. */
    }
  });
}
