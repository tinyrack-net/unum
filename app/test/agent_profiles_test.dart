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
    Future<void> press(String text) async {
      final target = find.text(text).last;
      await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
      await t.pumpAndSettle();
      await t.tap(target);
      await t.pumpAndSettle();
    }

    await press('Let other agents assign work to this agent');
    await press('Save');
    final withoutDelegation = await session.api.agents();
    expect(withoutDelegation.defaultId, migrated.id);
    expect(withoutDelegation.agents.single.toJson(), {...migrated.toJson(), 'allow_subagent': false});
    await press('Let other agents assign work to this agent');
    await press('Save');
    await press('Duplicate');
    await t.enterText(find.byType(EditableText).first, 'Reviewer');
    await t.pumpAndSettle();
    await press('Use the system default model');
    await press('Use as the default agent');
    await press('Advanced permissions');
    for (final entry in {
      'subagent_run': 'inherit',
      'subagent_spawn': 'ask',
      'service:s': 'deny',
      'service:s:72656164': 'ask',
    }.entries) {
      final control = t.widget<TRSelect<String>>(find.byKey(ValueKey(entry.key)));
      expect(control.items.map((i) => i.value), ['inherit', 'ask', 'deny']);
      control.onValueChange!(entry.value);
      await t.pumpAndSettle();
    }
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
      'subagent_spawn': 'ask',
      'service:s': 'deny',
      'service:s:72656164': 'ask',
    });
    await press('Original');
    await press('Delete');
    await press('Delete');
    expect((await session.api.agents()).agents.single.id, copy.id);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
