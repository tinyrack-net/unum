import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/provider_dialog.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

Future<void> press(WidgetTester t, String label) async {
  final target = find.text(label, findRichText: true).last;
  await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('new agent separates identity, instructions and permission navigation', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = DemoSession('settings.agents', '/settings/agents/new', AppStage.ready);
    session.backend.resources['/api/agents'] = const AgentProfiles(
      revision: 1,
      defaultId: 'a',
      agents: [AgentProfile(id: 'a', name: 'A')],
    ).toJson();
    addTearDown(session.dispose);
    final router = buildRouter(session);
    addTearDown(router.dispose);
    await t.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
      ),
    );
    await t.pumpAndSettle();
    Rect form(String label) =>
        t.getRect(find.ancestor(of: find.text(label), matching: find.byType(TRSettingsForm)));
    final identity = form('Name');
    expect(form('Role'), identity);
    const delegate = 'Let other agents assign work to this agent';
    final delegation = form(delegate);
    expect(form('Use as the default agent'), delegation);
    expect(delegation.left, identity.left);
    expect(delegation.right, identity.right);
    expect(delegation.top, greaterThan(identity.bottom));
    await t.enterText(find.byType(EditableText).first, 'Coach');
    await t.pumpAndSettle();
    final save = find.widgetWithText(TRButton, 'Save');
    expect(t.widget<TRButton>(save).onPressed, isNotNull);
    await press(t, delegate);
    expect(t.widget<TRButton>(save).onPressed, isNull);
    expect(find.textContaining('Describe the role'), findsOneWidget);
    await t.enterText(find.byType(EditableText).at(1), 'Reviews drafts');
    await t.pumpAndSettle();
    expect(t.widget<TRButton>(save).onPressed, isNotNull);
    expect(find.textContaining('Describe the role'), findsNothing);
    final instructions = form('Instructions');
    expect(instructions.left, identity.left);
    expect(instructions.right, identity.right);
    expect(instructions.top, greaterThan(form(delegate).bottom));
    Rect navigation(String label) =>
        t.getRect(find.ancestor(of: find.text(label), matching: find.byType(TRNavigationRow)));
    final tools = navigation('Tool permissions');
    final skills = navigation('Skill permissions');
    expect(tools.top, greaterThan(instructions.bottom));
    expect(skills.top, greaterThanOrEqualTo(tools.bottom));
    expect(tools.left, skills.left);
    expect(tools.right, skills.right);
    expect(find.text('Tool or service key'), findsNothing);
  });
  testWidgets('advanced heading and hint share a rail; long model stays above token actions', (t) async {
    await t.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = DemoSession('model.edit', '/', AppStage.ready);
    addTearDown(session.dispose);
    final id = 'long-model-id-' * 7;
    final provider = LlmProviderView.fromJson({
      'id': 'demo',
      'name': 'Demo',
      'preset': 'custom',
      'base_url': 'https://example.com',
      'key_source': 'none',
      'header_names': [],
      'model': id,
      'model_overrides': {
        id: {'context_window': 128000},
      },
    });
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TRButton(
              onPressed: () => showTREditor<LlmProviders>(
                context: context,
                builder: (_) => ProviderDialog(session: session, presets: const [], provider: provider),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await press(t, 'Open');
    await press(t, 'Model context windows');
    Rect text(String s) => t.getRect(find.text(s, findRichText: true).last);
    final title = text('Model context windows');
    final hint = text('Models not listed here use automatic limits.');
    expect(title.left, hint.left);
    final add = text('Add model limit');
    expect(text(id).top, greaterThan(title.bottom));
    expect(add.top, greaterThan(text('128,000 tokens').bottom));
    expect(hint.top, greaterThan(add.bottom));
    await press(t, '128,000 tokens');
    final field = find.byKey(const ValueKey('provider-window-tokens'));
    expect(text(id).bottom, lessThan(t.getRect(field).top));
    expect(text(id).height, greaterThan(text('Model ID').height));
    await t.enterText(field, '400000');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(find.text('400,000 tokens', findRichText: true), findsOneWidget);
  });
}
