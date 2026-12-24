import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/mcp_editor.dart';
import 'package:unum_app/src/pages/project_dialog.dart';
import 'package:unum_app/src/pages/provider_dialog.dart';
import 'package:unum_app/src/pages/setup_page.dart';

void main() {
  final l = lookupAppLocalizations(const Locale('en'));
  Finder field(String label) => find.byWidgetPredicate((w) => w is TRTextField && w.label == label);

  Future<void> open(WidgetTester t, Widget child) async {
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: child),
      ),
    );
    await t.pumpAndSettle();
  }

  for (final width in [390.0, 1280.0]) {
    testWidgets('new folder locks navigation until cancelled at $width', (t) async {
      await t.binding.setSurfaceSize(Size(width, 844));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final session = Scenario.find('chat.new')!.create();
      addTearDown(session.dispose);
      await open(t, NewProjectDialog(session: session));
      await t.tap(find.bySemanticsLabel(l.projectNewFolder).first);
      await t.pumpAndSettle();
      await t.enterText(find.byType(EditableText).last, 'draft');
      await t.pumpAndSettle();
      TRSelect<String> environment() => t.widget(find.byType(TRSelect<String>));
      TRNavigationRow folder() => t.widget(find.widgetWithText(TRNavigationRow, 'docs'));
      expect(environment().enabled, isFalse);
      expect(folder().onPressed, isNull);
      expect(find.text('draft'), findsOneWidget);
      await t.tap(find.bySemanticsLabel(l.projectCancelNew).first);
      await t.pumpAndSettle();
      expect(environment().enabled, isTrue);
      expect(folder().onPressed, isNotNull);
      await t.tap(find.text('docs'));
      await t.pumpAndSettle();
      expect(find.text(l.projectNoFoldersHere), findsOneWidget);
    });
  }

  testWidgets('MCP name validation is inline once and clears when corrected', (t) async {
    final session = Scenario.find('mcp.create')!.create();
    addTearDown(session.dispose);
    await open(t, McpEditor(session: session));
    await t.enterText(field(l.mcpServerURL), 'https://example.test/mcp');
    await t.pumpAndSettle();
    await t.enterText(field(l.commonName), '');
    await t.pumpAndSettle();
    await t.tap(find.text(l.mcpAdd));
    await t.pumpAndSettle();
    expect(find.text(l.mcpNameNeeded), findsOneWidget);
    expect(find.text(l.mcpCheckFields), findsOneWidget);
    await t.enterText(field(l.commonName), 'Example');
    await t.pumpAndSettle();
    expect(find.text(l.mcpNameNeeded), findsNothing);
    expect(find.text(l.mcpCheckFields), findsNothing);
  });

  testWidgets('setup keeps length guidance and shows mismatch only when needed', (t) async {
    final session = Scenario.find('auth.setup')!.create();
    addTearDown(session.dispose);
    await open(
      t,
      SetupPage(
        config: session.config!,
        status: session.status!,
        localCode: 'demo',
        onDone: (_) => fail('unexpected setup'),
      ),
    );
    expect(find.text(l.setupLength), findsOneWidget);
    expect(find.text(l.setupRepeat), findsNothing);
    await t.enterText(field(l.authEmail), "member@example.test");
    await t.enterText(field(l.authPassword), 'demo-input');
    await t.tap(find.text(l.commonContinue));
    await t.pumpAndSettle();
    expect(find.text(l.setupMismatch), findsOneWidget);
    await t.enterText(field(l.setupConfirm), 'demo-input');
    await t.pumpAndSettle();
    expect(find.text(l.setupMismatch), findsNothing);
  });

  testWidgets('saved header key keeps replacement guidance without an entry prompt', (t) async {
    final session = Scenario.find('model.edit')!.create();
    addTearDown(session.dispose);
    final provider = LlmProviderView.fromJson({
      'id': 'demo',
      'name': 'Demo',
      'preset': 'custom',
      'base_url': 'https://example.test',
      'model': 'demo',
      'auth': 'header',
      'auth_header': 'x-api-key',
      'key_source': 'vault',
      'header_names': [],
    });
    await open(t, ProviderDialog(session: session, presets: const [], provider: provider));
    final key = t.widget<TRTextField>(field(l.modelKey));
    expect(key.obscureText, isTrue);
    expect(key.helperText, isNull);
    final hint = find.text(l.providerKeeping, findRichText: true);
    expect(hint, findsOneWidget);
    expect(find.ancestor(of: hint, matching: find.byType(TRSettingsForm)), findsNothing);
    expect(key.placeholder, isNull);
    await t.enterText(field(l.modelUrl), 'https://new.example.test');
    await t.pumpAndSettle();
    expect(hint, findsNothing);
    final removal = find.widgetWithText(TRNavigationRow, l.providerRemoveCredentials);
    await t.ensureVisible(removal);
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel(l.providerRemoveCredentials), findsOneWidget);
    expect(t.widget<TRNavigationRow>(removal).checked, isFalse);
    await t.tap(find.text(l.providerRemoveCredentials));
    await t.pumpAndSettle();
    expect(t.widget<TRNavigationRow>(removal).checked, isTrue);
  });
}
