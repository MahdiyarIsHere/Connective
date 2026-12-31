import 'dart:async';
import 'dart:io';

import 'package:connective/main.dart';
import 'package:connective/models/connection_state.dart';
import 'package:connective/state/app_store.dart';
import 'package:connective/stitch/widgets/common.dart' show MotionTap;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const window = MethodChannel('window_manager');
  const tray = MethodChannel('tray_manager');
  late AppStore store;
  late List<String> windowCalls;

  Future<void> startApp(WidgetTester tester,
      {bool trayEnabled = false,
      required Future<dynamic> Function(MethodCall) onTrayCall}) async {
    SharedPreferences.setMockInitialValues({'minimizeToTray': trayEnabled});
    store = AppStore();
    addTearDown(store.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 1024);
    addTearDown(tester.view.reset);

    final messenger = tester.binding.defaultBinaryMessenger;
    windowCalls = [];
    messenger.setMockMethodCallHandler(window, (call) async {
      windowCalls.add(call.method);
      if (call.method == 'isMinimized') return false;
      return null;
    });
    messenger.setMockMethodCallHandler(tray, onTrayCall);
    await tester.pumpWidget(ConnectiveApp(store: store));
    await tester.pump();
  }

  Future<void> windowEvent(WidgetTester tester, String name) async {
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      window.name,
      window.codec.encodeMethodCall(MethodCall('onEvent', {'eventName': name})),
      null,
    );
    await tester.pump();
  }

  test('close can hide only with tray mode, an icon and a working menu', () {
    expect(canHideToTray(trayMode: false, trayActive: true, menuReady: true),
        isFalse);
    expect(canHideToTray(trayMode: true, trayActive: false, menuReady: true),
        isFalse);
    expect(canHideToTray(trayMode: true, trayActive: true, menuReady: false),
        isFalse);
  });

  testWidgets('Close waits for the tray, Show app restores, Minimize hides',
      (tester) async {
    final menuReady = Completer<void>();
    int? showId;
    await startApp(tester, onTrayCall: (call) async {
      if (call.method == 'setContextMenu') {
        final items = call.arguments['menu']['items'] as List;
        showId = items.singleWhere((i) => i['key'] == 'show_app')['id'] as int;
        await menuReady.future;
      }
      return null;
    });

    await tester.tap(find.widgetWithIcon(MotionTap, Icons.tune));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.bySemanticsLabel('Minimize to system tray').last);
    await tester.pump();
    expect(showId, isNotNull);

    await windowEvent(tester, 'close');
    expect(store.quitInProgress, isFalse);
    expect(windowCalls, isNot(contains('hide')));
    menuReady.complete();
    await tester.pump();
    expect(windowCalls, contains('hide'));
    expect(store.quitInProgress, isFalse);

    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      tray.name,
      tray.codec
          .encodeMethodCall(MethodCall('onTrayMenuItemClick', {'id': showId})),
      null,
    );
    await tester.pump(const Duration(milliseconds: 250));
    expect(windowCalls, containsAllInOrder(['show', 'focus']));
    windowCalls.clear();
    await windowEvent(tester, 'minimize');
    expect(windowCalls, ['hide']);
    expect(store.quitInProgress, isFalse);
  });

  testWidgets('tray follows verified connections, including during startup',
      (tester) async {
    final ready = Completer<void>();
    final icons = <String>[];
    String? toggle;
    final ext = Platform.isWindows ? 'ico' : 'png';
    await startApp(tester, trayEnabled: true, onTrayCall: (call) async {
      if (call.method == 'setContextMenu') {
        final items = call.arguments['menu']['items'] as List;
        toggle = items.singleWhere(
          (i) => i['key'] == 'toggle_connection',
        )['label'];
      }
      if (call.method == 'setIcon') {
        icons.add(
            File(call.arguments['iconPath'] as String).uri.pathSegments.last);
        await ready.future;
      }
      return null;
    });
    expect(icons, ['tray.$ext']);
    store.connectionState = ConnectionStates.connected;
    store.notifyListeners();
    ready.complete();
    await tester.pump();
    expect(icons.last, 'tray-connected.$ext');
    for (final state in [
      ConnectionStates.connected,
      ConnectionStates.reconnecting,
      ConnectionStates.error,
      ConnectionStates.connecting,
      ConnectionStates.connected,
      ConnectionStates.disconnected,
    ]) {
      store.connectionState = state;
      store.notifyListeners();
      await tester.pump();
      if (state == ConnectionStates.reconnecting) {
        expect(toggle, 'Disconnect');
        expect(find.text('Reconnecting…'), findsWidgets);
        expect(find.text('Disconnected'), findsNothing);
      }
      if (state == ConnectionStates.error) expect(toggle, 'Connect');
    }
    expect(icons, [
      'tray.$ext',
      'tray-connected.$ext',
      'tray.$ext',
      'tray-connected.$ext',
      'tray.$ext',
    ]);
  });

  testWidgets('saved tray mode handles Close immediately after launch',
      (tester) async {
    final icon = Completer<void>();
    await startApp(tester, trayEnabled: true, onTrayCall: (call) async {
      if (call.method == 'setIcon') await icon.future;
      return null;
    });
    await windowEvent(tester, 'close');
    expect(windowCalls, isEmpty);
    icon.complete();
    await tester.pump();
    expect(windowCalls, ['hide']);
    expect(store.quitInProgress, isFalse);
  });

  testWidgets('failed tray setup keeps a pending Close from disconnecting',
      (tester) async {
    final menu = Completer<void>();
    final trayCalls = <String>[];
    await startApp(tester, trayEnabled: true, onTrayCall: (call) async {
      trayCalls.add(call.method);
      if (call.method == 'setContextMenu') {
        await menu.future;
        throw PlatformException(code: 'menu-unavailable');
      }
      return null;
    });
    await windowEvent(tester, 'close');
    menu.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(windowCalls, isNot(contains('hide')));
    expect(store.quitInProgress, isFalse);
    expect(store.lastError, contains('System tray unavailable'));
    expect(trayCalls, containsAllInOrder(['setIcon', 'destroy']));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('minimizeToTray'), isFalse);
  });
}
