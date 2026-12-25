import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';

void main() {
  final l = lookupAppLocalizations(const Locale('en'));

  Future<void> open(WidgetTester tester, String scenario) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final live = AppSession();
    final locale = LocaleController(await SharedPreferences.getInstance());
    addTearDown(live.dispose);
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      DemoHost.preview(session: live, locale: locale, initial: Scenario.find(scenario)!),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('all-chat scope and remote address precede optional paste help', (tester) async {
    await open(tester, 'mcp.create');
    expect(find.byType(TRStepsRoot), findsNothing);
    expect(find.byType(TRRadioGroup), findsNothing);
    expect(find.byType(TRSettingsSection), findsNWidgets(3));
    expect(find.text(l.mcpSharedScope).hitTestable(), findsOneWidget);
    expect(tester.widget<TRSelect<String>>(find.byType(TRSelect<String>).first).value, 'remote');
    final paste = find.byType(TRTextField).first;
    final field = tester.widget<TRTextField>(paste);
    expect(field.label, l.mcpServerURL);
    expect(field.help, isNull);
    expect(find.ancestor(of: find.text(l.mcpPasteHelp), matching: find.byType(TRSettingsForm)), findsNothing);
    expect(find.text(l.mcpPasteHint), findsNothing);
    const url = 'https://mcp.notion.com/mcp';
    await tester.enterText(paste, url);
    await tester.pumpAndSettle();
    final toggle = find.text(l.mcpPasteHelp);
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text(l.mcpPasteHint), findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text(l.mcpPasteHint), findsNothing);
    expect(field.controller!.text, url);
    final address = tester
        .widgetList<TRTextField>(find.byType(TRTextField))
        .singleWhere((f) => f.label == l.mcpServerURL);
    expect(address.controller, same(field.controller));
    expect(address.controller!.text, url);
    await tester.enterText(paste, "");
    await tester.pump();
    expect(address.controller!.text, isEmpty);
    expect(find.text(l.mcpStepTestRemoteHint), findsOneWidget);
  });

  testWidgets('editing keeps the execution location without first-use controls', (tester) async {
    await open(tester, 'mcp.edit');
    expect(find.text(l.mcpEditRunsOn('Studio 1')), findsOneWidget);
    expect(find.text(l.mcpSharedScope), findsNothing);
    expect(find.text(l.mcpPasteHelp), findsNothing);
  });
}
