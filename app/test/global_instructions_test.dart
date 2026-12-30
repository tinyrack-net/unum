import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

const _agent = AgentProfile(id: 'a', name: 'Original', instructions: 'own text', inheritInstructions: true);
const _profiles = AgentProfiles(
  revision: 3,
  defaultId: 'a',
  globalInstructions: GlobalInstructions(content: 'shared text'),
  agents: [_agent],
);

Future<DemoSession> _open(WidgetTester t, String path, AgentProfiles data) async {
  await t.binding.setSurfaceSize(const Size(800, 1600));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final session = DemoSession('settings.agents', path, AppStage.ready);
  session.backend.resources['/api/agents'] = data.toJson();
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
  return session;
}

Future<void> _tap(WidgetTester t, String label) async {
  final target = label == 'Save'
      ? find.byWidgetPredicate((w) => w is TRIconButton && w.label == label)
      : find.text(label).last;
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

void main() {
  test('documents from older servers never gain fields those servers reject', () {
    const old = AgentProfiles(
      revision: 1,
      defaultId: 'a',
      agents: [AgentProfile(id: 'a', name: 'A')],
    );
    final json = AgentProfiles.fromJson(old.toJson()).toJson();
    expect(json.containsKey('global_instructions'), isFalse);
    expect((json['agents'] as List).single.containsKey('inherit_instructions'), isFalse);
    expect(AgentProfiles.fromJson(_profiles.toJson()).toJson(), _profiles.toJson());
    expect(_agent.withPermissions(const {}).inheritInstructions, isTrue);
  });

  testWidgets('agents list opens global instructions above the individual agents', (t) async {
    await _open(t, '/settings/agents', _profiles);
    final summary = find.text('Shared by every agent set to use them.');
    expect(t.getTopLeft(summary).dy, lessThan(t.getTopLeft(find.text('Original')).dy));
    expect(find.text('shared text'), findsNothing);
    await _tap(t, 'Global instructions');
    expect(find.text('shared text'), findsOneWidget);
    expect(find.text('Let Unum edit global instructions'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('global instructions are edited on their own page', (t) async {
    final session = await _open(t, '/settings/instructions', _profiles);
    TRIconButton save() =>
        t.widget<TRIconButton>(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Save'));
    expect(save().onPressed, isNull);
    expect(save().intent, TRIntent.primary);
    expect(save().appearance, TRAppearance.solid);
    expect(find.text('Save'), findsNothing);
    await t.enterText(find.byType(EditableText).last, 'draft');
    await t.pumpAndSettle();
    expect(save().onPressed, isNotNull);
    await t.enterText(find.byType(EditableText).last, 'shared text');
    await t.pumpAndSettle();
    expect(save().onPressed, isNull);
    await t.enterText(find.byType(EditableText).last, 'new shared text');
    await t.pumpAndSettle();
    expect(find.byType(TRSwitch), findsOneWidget);
    await _tap(t, 'Let Unum edit global instructions');
    await _tap(t, 'Save');
    expect(save().onPressed, isNull);
    final saved = await session.api.agents();
    expect(saved.globalInstructions!.toJson(), {
      'enabled': true,
      'content': 'new shared text',
      'agent_edit': true,
    });
    expect(saved.agents.single.toJson(), _agent.toJson());
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('switching to own instructions restores the kept text', (t) async {
    final session = await _open(t, '/settings/agents/a', _profiles);
    await t.enterText(find.byType(EditableText).first, ' Original ');
    await t.pumpAndSettle();
    expect(
      t.widget<TRIconButton>(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Save')).onPressed,
      isNull,
    );
    expect(find.text('own text'), findsNothing);
    expect(find.text('Use custom instructions'), findsNothing);
    expect(find.text("Let Unum edit this agent's instructions"), findsNothing);
    final source = t.widget<TRSelect<bool>>(find.byType(TRSelect<bool>));
    source.onValueChange!(false);
    await t.pumpAndSettle();
    expect(find.text('own text'), findsOneWidget);
    expect(find.text('Use custom instructions'), findsOneWidget);
    expect(find.text("Let Unum edit this agent's instructions"), findsOneWidget);
    await _tap(t, 'Save');
    final saved = await session.api.agents();
    expect(saved.agents.single.inheritInstructions, isFalse);
    expect(saved.agents.single.instructions, 'own text');
    expect(saved.globalInstructions!.content, 'shared text');
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a new agent starts with the global instructions', (t) async {
    await _open(t, '/settings/agents/new', _profiles);
    expect(t.widget<TRSelect<bool>>(find.byType(TRSelect<bool>)).value, isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an older server keeps the previous editor', (t) async {
    await _open(
      t,
      '/settings/agents',
      const AgentProfiles(
        revision: 1,
        defaultId: 'a',
        agents: [AgentProfile(id: 'a', name: 'A', instructions: 'own text')],
      ),
    );
    expect(find.text('Global instructions'), findsNothing);
    await _tap(t, 'A');
    expect(find.byType(TRSelect<bool>), findsNothing);
    expect(find.text('own text'), findsOneWidget);
    expect(find.text('Let Unum edit instructions'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
