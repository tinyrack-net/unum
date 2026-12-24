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

  testWidgets('duplicate, restrict, change default, preserve inactive instructions and delete', (t) async {
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = DemoSession('settings.agents', '/settings/agents/a', AppStage.ready);
    session.backend.resources['/api/agents'] = profiles.toJson();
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
    for (final hint in [l.instructionsHint, l.instructionsAgentEditHint, l.permProfileReview]) {
      final help = find.text(hint, findRichText: true);
      expect(help, findsOneWidget);
      expect(find.ancestor(of: help, matching: find.byType(TRSettingsForm)), findsNothing);
    }
    await press('Duplicate');
    await t.enterText(find.byType(EditableText).first, 'Reviewer');
    await t.pumpAndSettle();
    await press('Use the system default model');
    await press('Use as the default agent');
    await press('Tool permissions');
    expect(find.textContaining('Reviewer · Can only restrict'), findsOneWidget);
    await setPermission(t, '*', 'deny');
    await press('Subagents');
    await setPermission(t, 'subagent_run', 'inherit');
    expect(
      permissionControl(t, 'subagent_spawn').items.singleWhere((i) => i.value == 'auto').label,
      'Use global policy',
    );
    await setPermission(t, 'subagent_spawn', 'auto');
    await press('Calendar');
    await setPermission(t, 'service:s:*', 'deny');
    await setPermission(t, 'service:s:72656164', 'ask');
    await reviewPermissions(t, 5);
    expect(find.textContaining('Rules changed: 5'), findsOneWidget);
    await press('Apply');
    await press('Skill permissions');
    expect(find.byKey(const ValueKey('*')), findsNothing);
    await setPermission(t, 'skill:*', 'deny');
    await t.enterText(find.byType(EditableText), 'review');
    await t.pumpAndSettle();
    await setPermission(t, 'skill:review', 'auto');
    await reviewPermissions(t, 2);
    await press('Apply');
    expect((await session.api.agents()).agents.single.toJson(), migrated.toJson());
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
}
