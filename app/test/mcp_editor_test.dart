import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

/// Settings → MCP add and edit flows against the offline demo backend, which
/// mirrors envd's test-before-save rules for `/api/envs/{name}/mcp`.
void main() {
  final l = lookupAppLocalizations(const Locale('en'));

  Future<void> open(WidgetTester tester, String scenario, {Size size = const Size(1280, 800)}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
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

  testWidgets('a failing command explains itself and can be saved disabled', (tester) async {
    await open(tester, 'mcp.create.failed');
    expect(find.text(l.mcpCouldNotConnect), findsOneWidget);
    expect(find.text(l.mcpErrorNotFound), findsWidgets);
    expect(find.text('missing-server'), findsWidgets);

    await tester.ensureVisible(find.text(l.mcpSaveAnyway));
    await tester.pumpAndSettle();
    await tester.tap(find.text(l.mcpSaveAnyway));
    await tester.pumpAndSettle();
    // Saving without connecting must not start the broken command.
    expect(find.text(l.mcpCouldNotConnect), findsNothing);
    expect(tester.widget<TRSwitch>(find.byType(TRSwitch)).checked, isFalse);
  });

  testWidgets('disabled imports bypass testing, mixed batches must be split', (tester) async {
    await open(tester, 'mcp.create');
    final input = find.byType(EditableText).first;
    await tester.enterText(input, '{"a":{"command":"missing-tool","disabled":true},"b":{"command":"other"}}');
    await tester.pumpAndSettle();
    expect(find.text(l.mcpMixedEnabled), findsOneWidget);
    await tester.enterText(input, '{"command":"missing-tool","disabled":true}');
    await tester.pumpAndSettle();
    expect(find.text(l.mcpSaveAnyway), findsOneWidget);
    await tester.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.commonSave));
    await tester.pumpAndSettle();
    expect(find.text(l.mcpCouldNotConnect), findsNothing);
    expect(tester.widget<TRSwitch>(find.byType(TRSwitch)).checked, isFalse);
  });

  testWidgets('a pasted mcpServers document becomes a pick list', (tester) async {
    await open(tester, 'mcp.create.json');
    for (final name in ['filesystem', 'github', 'memory']) {
      expect(find.text(name), findsOneWidget);
    }
    // The demo environment already has filesystem and github; memory is new.
    expect(find.text(l.mcpReplaces), findsNWidgets(2));
    Finder box(String name) => find.descendant(
      of: find.ancestor(of: find.text(name), matching: find.byType(TRNavigationRow)),
      matching: find.byType(TRCheckbox),
    );
    // The row text names each entry once; the checkbox adds only its state.
    final handle = tester.ensureSemantics();
    final data = tester.getSemantics(box('github')).getSemanticsData();
    expect(data.label.split('\n').where((t) => t == 'github'), hasLength(1));
    handle.dispose();
    await tester.ensureVisible(box('github'));
    await tester.pumpAndSettle();
    await tester.tap(box('github'));
    await tester.pump();
    expect(tester.widget<TRCheckbox>(box('github')).checked, isFalse);
  });

  testWidgets('only selected imports count towards validity', (tester) async {
    await open(tester, 'mcp.create');
    await tester.enterText(
      find.byType(EditableText).first,
      '{"broken":{"url":"https://"},"good":{"command":"node"}}',
    );
    await tester.pumpAndSettle();
    Editing editing() => tester.widget<SettingsPage>(find.byType(SettingsPage).last).pattern as Editing;
    expect(editing().valid, isFalse);
    expect(find.text(l.mcpUrlNeeded), findsOneWidget);
    await tester.tap(find.byType(TRCheckbox).first);
    await tester.pumpAndSettle();
    expect(editing().valid, isTrue);
    expect(find.text(l.mcpUrlNeeded), findsNothing);
    await tester.tap(find.byType(TRCheckbox).last);
    await tester.pumpAndSettle();
    expect(editing().valid, isFalse);
    expect(find.text(l.mcpPickOne), findsOneWidget);
  });

  testWidgets('environments that cannot run a service say why', (tester) async {
    await open(tester, 'mcp.create');
    final where = tester.widget<TRSelect<String>>(find.byType(TRSelect<String>).first);
    expect(where.value, 'remote');
    expect(where.inlineValue, isTrue);
    final disabled = where.items.where((r) => !r.enabled);
    expect(disabled.map((r) => r.value), containsAll(['env:studio-2', 'env:studio-3']));
    expect(disabled.every((r) => r.description?.isNotEmpty == true), isTrue);
    expect(where.items.singleWhere((r) => r.value == 'env:studio-1').enabled, isTrue);
  });

  testWidgets('each environment option names where the program runs', (tester) async {
    await open(tester, 'mcp.create');
    expect(find.text(l.mcpEnvHint('Studio 1')), findsNothing);
    await tester.tap(find.text(l.mcpInternet));
    await tester.pumpAndSettle();
    expect(find.text(l.mcpEnvHint('Studio 1')), findsOneWidget);
    expect(find.textContaining('this computer'), findsNothing);
  });

  testWidgets('saved token choice is explicit and resets when the destination changes', (tester) async {
    await open(tester, 'mcp.create');
    await tester.enterText(find.byType(EditableText).first, 'https://api-1.invalid/mcp');
    await tester.pumpAndSettle();
    TRSelect<String> selector(String label) =>
        tester.widget(find.byWidgetPredicate((w) => w is TRSelect<String> && w.label == label));
    selector(l.providerAuth).onValueChange!('token');
    await tester.pumpAndSettle();
    final picker = selector(l.settingsVault);
    expect(picker.value, '');
    expect(picker.items[1].label, 'Studio 2');
    picker.onValueChange!(picker.items[1].value);
    await tester.pumpAndSettle();
    final token = find.byWidgetPredicate((w) => w is TRTextField && w.label == l.mcpToken);
    expect(token, findsNothing);
    await tester.enterText(find.byType(EditableText).first, 'https://other.invalid/mcp');
    await tester.pumpAndSettle();
    expect(selector(l.settingsVault).value, '');
    expect(token, findsOneWidget);
  });
  testWidgets('sign-in choices keep token storage visible and clear secrets on change', (tester) async {
    await open(tester, 'mcp.create');
    TRSelect<String> auth() =>
        tester.widget(find.byWidgetPredicate((w) => w is TRSelect<String> && w.label == l.providerAuth));
    expect(auth().inlineValue, isTrue);
    auth().onValueChange!('token');
    await tester.pumpAndSettle();
    expect(find.text(l.mcpSavedInTheVaultItIsNever), findsOneWidget);
    final token = find.byWidgetPredicate((w) => w is TRTextField && w.label == l.mcpToken);
    expect(find.byType(TRDisclosureRow), findsNothing);
    for (final label in [l.mcpHeader, l.mcpValue]) {
      final row = find.byWidgetPredicate((w) => w is TRTextField && w.label == label);
      expect(tester.widget<TRTextField>(row).inlineValue, isTrue);
    }
    await tester.enterText(token, 'test-only');
    auth().onValueChange!('none');
    await tester.pumpAndSettle();
    expect(token, findsNothing);
    auth().onValueChange!('token');
    await tester.pumpAndSettle();
    expect(tester.widget<TRTextField>(token).controller!.text, isEmpty);
  });

  testWidgets('list rows keep the status by the name and one detail line', (tester) async {
    await open(tester, 'settings.mcp');
    expect(find.textContaining(' 1 tools'), findsNothing);

    final handle = tester.ensureSemantics();
    // An offline environment's service is still a row that opens its page;
    // its switch keeps its own name instead of taking over the row.
    final row = find.ancestor(of: find.text('browser'), matching: find.byType(TRNavigationRow));
    final data = tester.getSemantics(find.text('browser')).getSemanticsData();
    expect(data.flagsCollection.isButton, isTrue);
    expect(data.label, startsWith('browser'));
    expect(data.label, isNot(contains(l.commonUse('browser'))));
    final toggle = tester.getSemantics(find.bySemanticsLabel(l.commonUse('browser'))).getSemanticsData();
    expect(toggle.hasAction(SemanticsAction.tap), isFalse);
    handle.dispose();

    // The badge sits on the title line, so the detail line stays one line.
    final badge = tester.getRect(find.descendant(of: row, matching: find.byType(TRBadge)));
    expect(badge.center.dy, closeTo(tester.getRect(find.text('browser')).center.dy, 2));
  });

  testWidgets('a pasted command fills the fields and suggests a name', (tester) async {
    await open(tester, 'mcp.create.command');
    expect(find.byType(TRStepsRoot), findsNothing);
    expect(find.byType(TRRadioGroup), findsNothing);
    final lists = tester.widgetList<TRTextRows>(find.byType(TRTextRows));
    expect(lists, hasLength(2));
    expect(lists.every((list) => list.settings), isTrue);
    expect(find.widgetWithText(TRNavigationRow, l.mcpAddArgument), findsOneWidget);
    final fields = tester.widgetList<EditableText>(find.byType(EditableText)).map((e) => e.controller.text);
    expect(fields, containsAll(['filesystem', 'npx']));
    expect(find.text(l.mcpStepSignIn), findsNothing);
    expect(find.byType(TRDisclosureRow), findsNothing);
    final folder = find.byWidgetPredicate((w) => w is TRTextField && w.label == l.mcpFolder);
    expect(tester.widget<TRTextField>(folder).inlineValue, isTrue);
    await tester.enterText(folder, '/work');
    await tester.pumpAndSettle();
    expect(tester.widget<TRTextField>(folder).controller!.text, '/work');
  });

  testWidgets('a replacement discards the old command, folder and variables', (tester) async {
    await open(tester, 'mcp.create');
    final input = find.byType(EditableText).first;
    await tester.enterText(input, '{"command":"npx","cwd":"/work","env":{"A":"1"}}');
    await tester.pumpAndSettle();
    expect(find.text('/work'), findsOneWidget);
    expect(tester.widget<EditableText>(input).controller.text, isEmpty);
    await tester.enterText(input, 'uvx demo');
    await tester.pumpAndSettle();
    expect(find.text('/work'), findsNothing);
    expect(tester.widget<TRTextRows>(find.byType(TRTextRows).last).value, isEmpty);
    await tester.enterText(input, '{"url":"https://example.org/mcp"}');
    await tester.pumpAndSettle();
    expect(find.text('https://example.org/mcp'), findsOneWidget);
    expect(find.byType(TRTextRows), findsNothing);
    expect(tester.widget<TRSelect<String>>(find.byType(TRSelect<String>).first).value, 'remote');
  });

  testWidgets('typing an address keeps the place and follows the suggested name', (tester) async {
    await open(tester, 'mcp.create');
    final paste = find.byType(EditableText).first;
    for (final text in ['h', 'https://mcp.notion.com', 'https://mcp.notion.com/mcp']) {
      await tester.enterText(paste, text);
      await tester.pump();
    }
    final location = tester.widget<TRSelect<String>>(find.byType(TRSelect<String>).first);
    expect(location.value, 'remote');
    final name = tester.widgetList<EditableText>(find.byType(EditableText)).elementAt(1).controller;
    expect(name.text, 'Notion');
    name.text = 'My Notion';
    await tester.enterText(paste, 'https://mcp.linear.app/mcp');
    await tester.pump();
    expect(name.text, 'My Notion');

    // A pasted command moves the service to a computer that can run it.
    await tester.enterText(paste, 'npx -y @playwright/mcp');
    await tester.pump();
    expect(tester.widget<TRSelect<String>>(find.byType(TRSelect<String>).first).value, 'env:studio-1');
  });

  // Overflow and layout errors fail the test, so every MCP screen is laid
  // out at desktop, phone and the narrowest supported width.
  for (final scenario in [
    'settings.mcp',
    'settings.mcp.empty',
    'mcp.filter',
    'mcp.create',
    'mcp.create.command',
    'mcp.create.json',
    'mcp.create.failed',
    'mcp.detail',
    'mcp.detail.local',
    'mcp.detail.error',
  ]) {
    for (final size in const [Size(1280, 800), Size(390, 844), Size(320, 640)]) {
      testWidgets('$scenario lays out at ${size.width.toInt()}px', (tester) async {
        await open(tester, scenario, size: size);
        expect(tester.takeException(), isNull);
      });
    }
  }
}
