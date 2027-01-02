import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart' show ApiException;
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/connect_page.dart';

Future<AppLocalizations> showConnection(
  WidgetTester t, {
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
  testWidgets('desktop accepts a server address immediately', (t) async {
    String? connected;
    final l = await showConnection(t, onConnect: (value) => connected = value);
    await t.enterText(input, 'example.test');
    await t.pumpAndSettle();
    expect(connected, isNull);
    await t.tap(find.widgetWithText(TRButton, l.authConnect));
    await t.pumpAndSettle();
    expect(connected, url);
  });
  testWidgets('wrong protocol asks for an update, not another address', (t) async {
    final l = await showConnection(
      t,
      url: url,
      onConnect: (_) => throw const ApiException(0, 'untrusted', code: 'protocol_mismatch'),
    );
    await t.tap(find.widgetWithText(TRButton, l.authConnect));
    await t.pumpAndSettle();
    expect(find.text(l.coreProtocolMismatch), findsOneWidget);
    expect(find.text('untrusted'), findsNothing);
  });
  testWidgets('desktop shows a saved address immediately', (t) async {
    await showConnection(t, url: url);
    expect(input, findsOneWidget);
    expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, url);
  });
  testWidgets('desktop shows an initial error even without an address', (t) async {
    await showConnection(t, error: 'Offline');
    expect(input, findsOneWidget);
    expect(find.text('Offline'), findsOneWidget);
  });
}
