import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

import 'permission_test_helpers.dart';

const migrated = AgentProfile(
  id: 'a',
  name: 'Original',
  description: 'Review changes',
  instructions: 'Saved but inactive',
  enabled: false,
  agentEdit: true,
  allowSubagent: true,
  permissions: {'subagent_run': 'deny', 'unavailable': 'ask'},
  model: ModelSelection('demo', 'demo'),
);
const profiles = AgentProfiles(revision: 7, defaultId: 'a', agents: [migrated]);

void main() {
  test('PUT replaces the profile document and returns the authoritative revision', () async {
    final calls = <String>[];
    final client = MockClient((r) async {
      calls.add('${r.method} ${r.url.path}');
      if (r.method == 'PUT') {
        final json = jsonDecode(r.body) as Map;
        expect(json, profiles.toJson());
        expect(json['agents'][0]['model'], {'provider': 'demo', 'model': 'demo'});
      }
      return http.Response(jsonEncode({...profiles.toJson(), 'revision': 8}), 200);
    });
    addTearDown(client.close);
    final api = CoreApi(const CoreConfig(baseUrl: 'https://example.invalid/prefix'), client: client);
    final result = await api.saveAgents(profiles);
    expect(calls, ['PUT /prefix/api/agents']);
    expect(result.revision, 8);
    expect(result.agents.single.toJson(), migrated.toJson());
  });

  testWidgets('duplicate, override, change default, preserve inactive instructions and delete', (t) async {
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = DemoSession('settings.agents', '/settings/agents/a', AppStage.ready);
    session.backend.resources['/api/agents'] = profiles.toJson();
    await session.api.savePolicy(
      ToolPolicy(
        mode: 'auto',
        rules: {'subagent_spawn': 'deny', 'service:s:72656164': 'deny', 'skill:review': 'deny'},
      ),
    );
    session.backend.resources['/api/skills'] = [
      {
        'id': 'review',
        'name': 'review',
        'description': 'Review code',
        'source': 'user',
        'enabled': true,
        'files': [],
        'updated_at': 1,
      },
    ];
    session.backend.resources['/api/mcp'] = [
      {
        'id': 's',
        'name': 'Calendar',
        'title': 'Calendar',
        'enabled': true,
        'url': 'https://example.invalid',
        'auth': 'none',
        'source': 'user',
        'status': 'connected',
        'tools': [
          {'name': 'read'},
        ],
      },
    ];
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
    Future<void> press(String label) => pressPermission(t, label);

    await press('Let other agents assign work to this agent');
    await press('Save');
    final withoutDelegation = await session.api.agents();
    expect(withoutDelegation.defaultId, migrated.id);
    expect(withoutDelegation.agents.single.toJson(), {...migrated.toJson(), 'allow_subagent': false});
    await press('Let other agents assign work to this agent');
    await press('Save');
    final duplicate = find.widgetWithText(TRNavigationRow, 'Duplicate');
    expect(t.widget<TRNavigationRow>(duplicate).disclosure, isFalse);
    final l = t.element(duplicate).l10n;
    expect(find.text(l.instructionsAgentEdit), findsOneWidget);
    await press('Duplicate');
    await t.enterText(find.byType(EditableText).first, 'Reviewer');
    await t.pumpAndSettle();
    await press('Use the system default model');
    await press('Use as the default agent');
    await press('Tool permissions');
    expect(find.text(l.permNamedScope('Reviewer')), findsOneWidget);
    await setPermission(t, '*', 'auto');
    await press('Environments');
    await setPermission(t, 'env_exec', 'auto');
    await setPermission(t, '*', 'deny');
    await press('Subagents');
    await setPermission(t, 'subagent_run', 'inherit');
    expect(
      permissionControl(t, 'subagent_spawn').items.singleWhere((i) => i.value == 'auto').label,
      l.permAllow,
    );
    await setPermission(t, 'subagent_spawn', 'auto');
    await press('Calendar');
    await setPermission(t, 'service:s:*', 'deny');
    await setPermission(t, 'service:s:72656164', 'ask');
    expect(permissionSave(), findsNothing);
    await leavePermissions(t);
    await press('Skill permissions');
    expect(find.byKey(const ValueKey('*')), findsNothing);
    await setPermission(t, 'skill:*', 'deny');
    await searchPermissions(t, 'review');
    await setPermission(t, 'skill:review', 'auto');
    await leavePermissions(t);
    expect((await session.api.agents()).agents, hasLength(1));
    await press('Save');
    final data = await session.api.agents();
    expect(data.agents.first.toJson(), migrated.toJson());
    final copy = data.agents.last;
    expect(copy.id, isNot('a'));
    expect(data.defaultId, copy.id);
    expect(copy.name, 'Reviewer');
    expect(copy.model, isNull);
    expect(copy.instructions, migrated.instructions);
    expect(copy.enabled, isFalse);
    expect(copy.agentEdit, isTrue);
    expect(copy.allowSubagent, isTrue);
    expect(copy.permissions, {
      'unavailable': 'ask',
      'env_exec': 'auto',
      '*': 'deny',
      'skill:*': 'deny',
      'skill:review': 'auto',
      'subagent_spawn': 'auto',
      'service:s:*': 'deny',
      'service:s:72656164': 'ask',
    });
    await press('Original');
    await press('Delete');
    await press('Delete');
    expect((await session.api.agents()).agents.single.id, copy.id);
    await t.pumpWidget(const SizedBox.shrink());
  });

  Future<DemoSession> openAgent(WidgetTester t, AgentProfiles data) async {
    final session = DemoSession('settings.agents', '/settings/agents/a', AppStage.ready);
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

  const other = AgentProfile(id: 'b', name: 'Other');
  const pair = AgentProfiles(revision: 7, defaultId: 'a', agents: [migrated, other]);

  testWidgets('one Save writes permissions with the fields and keeps outside changes', (t) async {
    final session = await openAgent(t, pair);
    await t.enterText(find.byType(EditableText).first, 'Draft name');
    await t.pumpAndSettle();
    await pressPermission(t, 'Tool permissions');
    await setPermission(t, '*', 'deny');
    expect(permissionSave(), findsNothing);
    // Leaving the route from here would lose the whole draft.
    final exit = Future.value(session.settingsExits.check(SettingsDraft.instructions));
    await t.pumpAndSettle();
    expect(find.text('Discard changes?'), findsOneWidget);
    await pressPermission(t, 'Cancel');
    expect(await exit, isFalse);
    // Back only returns to the draft.
    await leavePermissions(t);
    expect(find.text('Discard changes?'), findsNothing);
    expect((await session.api.agents()).revision, 7);
    await pressPermission(t, 'Tool permissions');
    expect(permissionControl(t, '*').value, 'deny');
    await leavePermissions(t);

    // Another client edits a different agent and a field untouched here.
    session.backend.resources['/api/agents'] = AgentProfiles(
      revision: 8,
      defaultId: 'a',
      agents: [
        AgentProfile.fromJson({...migrated.toJson(), 'description': 'Newer role'}),
        const AgentProfile(id: 'b', name: 'Renamed'),
      ],
    ).toJson();
    await savePermissions(t);
    final data = await session.api.agents();
    expect(data.revision, 9);
    expect(data.agents.first.toJson(), {
      ...migrated.toJson(),
      'name': 'Draft name',
      'description': 'Newer role',
      'permissions': {...migrated.permissions, '*': 'deny'},
    });
    expect(data.agents.last.name, 'Renamed');
    expect(canSavePermissions(t), isFalse);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('permissions changed on both sides conflict and keep the whole draft', (t) async {
    final session = await openAgent(t, pair);
    await t.enterText(find.byType(EditableText).first, 'Draft name');
    await t.pumpAndSettle();
    await pressPermission(t, 'Tool permissions');
    await setPermission(t, '*', 'deny');
    await leavePermissions(t);
    session.backend.resources['/api/agents'] = AgentProfiles(
      revision: 8,
      defaultId: 'a',
      agents: [
        migrated.withPermissions({'fetch': 'deny'}),
        other,
      ],
    ).toJson();
    for (var attempt = 0; attempt < 2; attempt++) {
      await savePermissions(t);
      expect(find.textContaining('Unum changed this item'), findsOneWidget);
      final data = await session.api.agents();
      expect(data.revision, 8);
      expect(data.agents.first.permissions, {'fetch': 'deny'});
      expect(t.widget<EditableText>(find.byType(EditableText).first).controller.text, 'Draft name');
      expect(canSavePermissions(t), isTrue);
    }
    await pressPermission(t, 'Tool permissions');
    expect(permissionControl(t, '*').value, 'deny');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
