import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';

Future<AppLocalizations> showConnection(
  WidgetTester t, {
  bool local = true,
  String? url,
  String? error,
  ValueChanged<String>? onConnect,
}) async {
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: ConnectPage(
        initialUrl: url,
        error: error,
        onLocal: local ? () async => fail('unexpected local start') : null,
        onConnect: (address, _) async {
          onConnect?.call(address);
        },
      ),
    ),
  );
  await t.pumpAndSettle();
  return t.element(find.byType(ConnectPage)).l10n;
}

void main() {
  const url = 'https://example.test';
  final input = find.byType(EditableText).hitTestable();
  testWidgets('desktop reveals an existing server without starting a local one', (t) async {
    String? connected;
    final l = await showConnection(t, onConnect: (value) => connected = value);
    expect(find.text(l.desktopStart), findsOneWidget);
    expect(input, findsNothing);
    final toggle = find.text(l.connectExisting);
    await t.tap(toggle);
    await t.pumpAndSettle();
    await t.enterText(input, 'example.test');
    await t.tap(find.text(l.commonBack));
    await t.pumpAndSettle();
    expect(input, findsNothing);
    await t.tap(toggle);
    await t.pumpAndSettle();
    expect(connected, isNull);
    await t.tap(find.widgetWithText(TRButton, l.authConnect));
    await t.pumpAndSettle();
    expect(connected, url);
  });
  testWidgets('desktop shows a saved address immediately', (t) async {
    await showConnection(t, url: url);
    expect(input, findsOneWidget);
    expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, url);
  });
  testWidgets('desktop shows an initial error even without an address', (t) async {
    await showConnection(t, error: 'Offline');
    expect(input, findsNothing);
    expect(find.text('Offline'), findsOneWidget);
  });
  testWidgets('remote only clients go straight to the address', (t) async {
    final l = await showConnection(t, local: false);
    expect(find.text(l.connectExisting), findsNothing);
    expect(find.text(l.desktopStart), findsNothing);
    expect(input, findsOneWidget);
    expect(find.widgetWithText(TRButton, l.authConnect), findsOneWidget);
  });
}
