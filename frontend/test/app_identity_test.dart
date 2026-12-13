import 'package:connective/stitch/pages/routing_page.dart';
import 'package:connective/stitch/state.dart';
import 'package:connective/widgets/app_identity.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Inventory extends ConnectiveState {
  @override
  List<StitchAppRow> get liveApps => const [
        StitchAppRow(
            id: 'chromium-browser',
            name: 'chromium-browser',
            count: 13,
            checked: true),
        StitchAppRow(
            id: 'org.example.notes',
            name: 'org.example.notes',
            count: 0,
            checked: false),
      ];
}

void main() {
  testWidgets('search by launcher name or ID and toggle the original rule',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 1200);
    addTearDown(tester.view.reset);
    final state = _Inventory();
    addTearDown(state.dispose);
    final selected = <String>[];
    state.onAppToggled = (id, value) {
      if (value) selected.add(id);
    };
    const channel = MethodChannel('dev.connective/app_identity');
    final messenger = tester.binding.defaultBinaryMessenger;
    var requests = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      requests++;
      return {
        'chromium-browser': {'label': 'Chromium Web Browser'},
        'org.example.notes': {
          'label': 'Notebook',
          'icon': Uint8List.fromList([1, 2])
        },
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: RoutingPage(state: state, onNavigate: (_) {}))));
    await tester.pump();
    expect(find.text('Chromium'), findsOneWidget);
    expect(find.text('chromium-browser'), findsOneWidget);
    expect(find.text('Running ×13'), findsOneWidget);
    expect(find.text('Notebook'), findsOneWidget);
    expect(tester.widgetList<AppLogo>(find.byType(AppLogo)).last.bytes, [1, 2]);
    final filter = find.widgetWithText(TextField, 'Filter apps...');
    await tester.enterText(filter, 'NOTEBOOK');
    await tester.pump();
    expect(find.text('Chromium'), findsNothing);
    await tester.enterText(filter, 'org.example');
    await tester.pump();
    await tester.ensureVisible(find.text('Notebook'));
    await tester.tap(find.text('Notebook'));
    expect(selected, ['org.example.notes']);
    expect(requests, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
