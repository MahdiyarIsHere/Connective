import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import '../state/app_store.dart';
import 'server_order.dart';

/// Incoming Android intents stay pending until the navigator is visible.
class AppLockScope extends InheritedWidget {
  final bool locked;
  const AppLockScope({super.key, required this.locked, required super.child});
  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AppLockScope>()?.locked ??
      false;
  @override
  bool updateShouldNotify(AppLockScope oldWidget) => oldWidget.locked != locked;
}

Locale? preferredLocale(AppStore store) =>
    switch (store.insights.value('language')) {
      'en' => const Locale('en'),
      'fa' => const Locale('fa'),
      _ => null,
    };

class AppPreferences extends StatefulWidget {
  final AppStore store;
  final Widget child;
  const AppPreferences(this.store, this.child, {super.key});
  @override
  State<AppPreferences> createState() => _PreferencesState();
}

class _PreferencesState extends State<AppPreferences>
    with WidgetsBindingObserver {
  late bool locked = Platform.isAndroid && widget.store.insights.flag('lock');
  bool authenticating = false;
  static const channel = MethodChannel('connective/actions');
  String lastStatus = '';
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isAndroid) {
      widget.store.addListener(sync);
      sync();
    }
  }

  void sync() {
    final store = widget.store;
    final server = store.private || store.insights.flag('lock')
        ? ''
        : store.activeServer?.displayName ?? '';
    final secure = store.insights.flag('lock') || store.private;
    final prefs = store.insights;
    final policy = {
      'boot': prefs.flag('boot'),
      'wifi': !prefs.flag('skipWifi'),
      'cellular': !prefs.flag('skipCellular'),
      'tile': prefs.value('tile', 'toggle'),
      'trusted': prefs.value('trusted'),
      'details': prefs.flag('details'),
      'status': store.connectionState,
    };
    final key = '$policy/$server/$secure';
    if (key == lastStatus) return;
    lastStatus = key;
    channel.invokeMethod<void>('state', {
      ...policy,
      'connected': store.connectionState == 'connected',
      'name': server,
      'secure': secure
    }).catchError((_) {
      lastStatus = '';
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.store.removeListener(sync);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      widget.store.insights.save();
    }
    if ((state == AppLifecycleState.paused ||
            state == AppLifecycleState.hidden) &&
        Platform.isAndroid &&
        widget.store.insights.flag('lock') &&
        !locked) {
      setState(() => locked = true);
    }
    if (state == AppLifecycleState.resumed &&
        !widget.store.backendAlive &&
        !Platform.isAndroid &&
        !widget.store.quitInProgress) {
      widget.store.reconnect();
    }
  }

  Future<void> unlock() async {
    if (authenticating) return;
    authenticating = true;
    try {
      final ok = await LocalAuthentication().authenticate(
          localizedReason: tr(context, 'Unlock Connective', 'باز کردن کانکتیو'),
          persistAcrossBackgrounding: true);
      if (mounted &&
          ok &&
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.paused &&
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.hidden) {
        setState(() => locked = false);
      }
    } catch (_) {
    } finally {
      authenticating = false;
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: widget.store.insights,
      builder: (context, _) {
        final h = widget.store.insights;
        if (!h.flag('lock')) locked = false;
        final mq = MediaQuery.of(context);
        return MediaQuery(
            data: mq.copyWith(
                disableAnimations:
                    mq.disableAnimations || h.flag('reduceMotion')),
            child: Stack(fit: StackFit.expand, children: [
              ExcludeFocus(
                  excluding: locked,
                  child: TickerMode(
                      enabled: !locked,
                      child: Offstage(
                          offstage: locked,
                          child: AppLockScope(
                              locked: locked, child: widget.child)))),
              if (locked)
                Material(
                    child: Center(
                        child: FilledButton.icon(
                            onPressed: unlock,
                            icon: const Icon(Icons.fingerprint),
                            label: Text(tr(context, 'Unlock Connective',
                                'باز کردن کانکتیو'))))),
            ]));
      });
}
