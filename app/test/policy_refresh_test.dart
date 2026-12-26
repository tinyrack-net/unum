import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/agent_permissions.dart';
import 'package:unum_app/src/pages/policy_page.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

import 'permission_test_helpers.dart';

class _Session implements AppSession {
  @override
  final activity = ActivityStore();
  @override
  final settingsExits = SettingsExits();
  @override
  final _Api api = _Api();
  @override
  late final queries = SessionQueries(api);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Api implements CoreApi {
  ToolPolicy current = ToolPolicy(mode: 'ask', rules: {}, revision: 7);
  Completer<ToolPolicy>? read;
  Completer<void>? write;
  bool offline = false;
  final writes = <ToolPolicy>[];

  @override
  Future<String> skillAccess() async => 'read_write';

  List<McpServerInfo> servers = [];
  List<PolicyTool> extra = [];
  int catalogReads = 0;
  bool catalogOffline = false;

  @override
  Future<List<McpServerInfo>> mcpServers() async => servers;

  @override
  Future<List<PolicyTool>> policyTools() async {
    catalogReads++;
    if (catalogOffline) throw const ApiException(503, 'Catalog unavailable');
    return [...policyCatalog(current, servers: servers), ...extra];
  }

  @override
  Future<List<PodSummary>> toolCapsules() async => [];

  @override
  Future<List<SkillSummary>> skills() async => [
    for (final source in ['user', 'system'])
      SkillSummary.fromJson({
        'id': source,
        'name': 'review-$source',
        'description': 'Review code',
        'enabled': true,
        'source': source,
        'files': [],
        'updated_at': 1,
      }),
  ];

  @override
  Future<ToolPolicy> policy() async {
    if (offline) throw const ApiException(503, 'Policy unavailable');
    if (read case final pending?) return pending.future;
    return current;
  }

  @override
  Future<ToolPolicy> savePolicy(ToolPolicy next) async {
    writes.add(next);
    await write?.future;
    if (next.revision != current.revision) {
      throw const ApiException(400, 'Permissions changed. Reopen settings and try again.');
    }
    return current = ToolPolicy(mode: next.mode, rules: next.rules, revision: next.revision + 1);
  }

  AgentProfiles profiles = const AgentProfiles(revision: 1, defaultId: 'a', agents: []);
  final agentWrites = <AgentProfiles>[];
  @override
  Future<AgentProfiles> agents() async => profiles;
  @override
  Future<AgentProfiles> saveAgents(AgentProfiles value) async {
    agentWrites.add(value);
    if (value.revision != profiles.revision) throw const ApiException(409, 'Changed');
    return profiles = AgentProfiles(
      revision: value.revision + 1,
      defaultId: value.defaultId,
      agents: value.agents,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

McpServerInfo _server({bool readOnly = true}) => McpServerInfo.fromJson({
  'id': 'demo',
  'name': 'demo',
  'title': 'Demo',
  'url': 'https://example.test',
  'auth': 'none',
  'enabled': true,
  'source': 'user',
  'status': 'connected',
  'tools': [
    {'name': 'list', 'description': 'List items', 'read_only': readOnly},
    {'name': 'buy', 'description': 'Buy items'},
  ],
});
final _list = serviceToolKey('service:demo:', 'list');
final _buy = serviceToolKey('service:demo:', 'buy');

AgentProfile _agent(_Session session, [Map<String, String> rules = const {}]) {
  final agent = AgentProfile(id: 'a', name: 'Reviewer', permissions: rules);
  session.api.profiles = AgentProfiles(revision: 3, defaultId: 'a', agents: [agent]);
  return agent;
}

Widget _app(Widget body) => MaterialApp(
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(body: body),
);

void main() {
  testWidgets('global skill exceptions preserve tool restrictions and limit system skills', (t) async {
    final session = _Session();
    const tools = {'*': 'deny', 'env_exec': 'auto', 'service:s:*': 'ask'};
    session.api.current = ToolPolicy(mode: 'smart', rules: tools, revision: 9);
    await t.pumpWidget(_app(PolicySettings(session: session)));
    await t.pumpAndSettle();
    await pressPermission(t, 'Skill permissions');
    expect(find.byKey(const ValueKey('*')), findsNothing);
    await setPermission(t, 'skill:*', 'deny');
    await searchPermissions(t, 'review');
    expect(permissionControl(t, 'skill:system').items.map((i) => i.value), ['inherit', 'ask', 'deny']);
    await setPermission(t, 'skill:user', 'auto');
    expect(session.api.writes, isEmpty);
    await savePermissions(t);
    expect(session.api.writes.single.toJson(), {
      'mode': 'smart',
      'rules': {...tools, 'skill:*': 'deny', 'skill:user': 'auto'},
      'revision': 9,
    });
    expect(permissionControl(t, 'skill:user').value, 'auto');
    expect(canSavePermissions(t), isFalse);
  });

  testWidgets('every browser confirmation has its own permission', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(mode: 'auto', rules: {}, revision: 3);
    await t.pumpWidget(_app(PermissionPage(session: session, skills: false)));
    await t.pumpAndSettle();
    await pressPermission(t, 'Browser');
    for (final key in [
      'browser_click',
      'browser_type',
      'browser_press',
      'browser_back',
      'browser_popup',
      'browser_upload',
      'browser_download',
      'browser_share',
      'browser_site',
      'browser_action_url',
      'browser_link',
    ]) {
      expect(permissionControl(t, key).items.map((i) => i.value), ['inherit', 'auto', 'ask', 'deny']);
    }
    await setPermission(t, 'browser_action_url', 'ask');
    await setPermission(t, 'browser_upload', 'deny');
    await savePermissions(t);
    expect(session.api.writes.single.rules, {'browser_action_url': 'ask', 'browser_upload': 'deny'});
    expect(session.api.writes.single.mode, 'auto');
  });

  for (final fails in [false, true]) {
    testWidgets(
      'Policy save blocks duplicate writes and supersedes late refresh ${fails ? 'failure' : 'success'}',
      (tester) async {
        final session = _Session();
        final original = await session.queries.fetch(Queries.policy);
        final read = session.api.read = Completer<ToolPolicy>();
        final write = session.api.write = Completer<void>();
        await tester.pumpWidget(_app(PolicySettings(session: session)));
        PermissionModePicker picker() =>
            tester.widget<PermissionModePicker>(find.byType(PermissionModePicker));
        final change = picker().onChanged;
        change('smart');
        change('auto');
        expect(session.api.writes.single.mode, 'smart');
        await tester.pump();
        expect(picker().disabled, isTrue);
        expect(picker().value, 'ask');
        write.complete();
        await tester.pumpAndSettle();
        expect(picker().value, 'smart');
        expect(picker().disabled, isFalse);
        if (fails) {
          read.completeError(const ApiException(503, 'Stale failure'));
        } else {
          read.complete(original);
        }
        await tester.pumpAndSettle();
        expect(picker().value, 'smart');
        expect(find.byType(SettingsErrorState), findsNothing);
        expect(session.queries.peek(Queries.policy), isNot(same(original)));
      },
    );
  }

  for (final service in [false, true]) {
    testWidgets(
      '${service ? 'Service' : 'Global'} permissions show refresh errors alongside cached values and retry reads',
      (tester) async {
        final session = _Session();
        await session.queries.fetch(Queries.policy);
        session.api.offline = true;
        final editor = service
            ? ServicePermissionLink(session: session, server: _server())
            : PolicySettings(session: session);
        await tester.pumpWidget(_app(editor));
        await tester.pumpAndSettle();
        String? value() => service
            ? (tester.widget<TRNavigationRow>(find.byType(TRNavigationRow)).trailing! as Text).data
            : tester.widget<PermissionModePicker>(find.byType(PermissionModePicker)).value;
        expect(value(), service ? 'Use default' : 'ask');
        expect(find.byType(SettingsErrorState), findsOneWidget);
        expect(find.text('Policy unavailable'), findsOneWidget);
        session.api.offline = false;
        session.api.current = ToolPolicy(mode: 'smart', rules: {'service:demo:*': 'deny'}, revision: 8);
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsErrorState), findsNothing);
        expect(value(), service ? 'Deny' : 'smart');
        if (service) {
          await pressPermission(tester, 'Permissions');
          expect(permissionControl(tester, 'service:demo:*').value, 'deny');
        }
        expect(session.api.writes, isEmpty);
      },
    );
  }

  testWidgets('an unknown server tool appears under its key, a new group too', (t) async {
    final session = _Session();
    session.api.extra = [policyTool('env_teleport', 'env_*'), policyTool('orbit_scan', 'orbit_*')];
    await t.pumpWidget(_app(PermissionPage(session: session, skills: false)));
    await t.pumpAndSettle();
    await pressPermission(t, 'Environments');
    expect(find.text('env_teleport'), findsOneWidget);
    final control = permissionControl(t, 'env_teleport');
    expect(control.label, 'env_teleport');
    expect(control.items.first.description, 'About env_teleport');
    // Known tools keep their translated label and order.
    expect(permissionControl(t, 'env_exec').label, 'Run commands');
    expect(
      t.getTopLeft(find.byKey(const ValueKey('env_exec'))).dy,
      lessThan(t.getTopLeft(find.byKey(const ValueKey('env_teleport'))).dy),
    );
    await setPermission(t, 'env_teleport', 'deny');
    await searchPermissions(t, 'orbit');
    expect(permissionControl(t, 'orbit_scan').value, 'inherit');
    await savePermissions(t);
    expect(session.api.writes.single.rules, {'env_teleport': 'deny'});
  });

  testWidgets('environment services belong to Environments and inherit its rule', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(mode: 'auto', rules: {'*': 'ask', 'env_*': 'deny'}, revision: 3);
    await t.pumpWidget(_app(PermissionPage(session: session, skills: false)));
    await t.pumpAndSettle();
    expect(find.text('Default: Deny', findRichText: true), findsOneWidget);
    await pressPermission(t, 'Environments');
    expect(permissionControl(t, 'env_service:*').value, 'inherit');
    expect(permissionControl(t, 'env_service:*').items.first.label, 'Default · Deny');
    await setPermission(t, 'env_service:*', 'ask');
    expect(find.text('Default: Deny · Ask first 1', findRichText: true), findsOneWidget);
    await savePermissions(t);
    expect(session.api.writes.single.rules, {'*': 'ask', 'env_*': 'deny', 'env_service:*': 'ask'});
  });

  testWidgets('an agent profile counts global limits but keeps its own draft', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(mode: 'auto', rules: {'env_exec': 'deny', 'env_list': 'ask'});
    final agent = _agent(session, {'env_exec': 'auto'});
    await t.pumpWidget(_app(PermissionPage(session: session, skills: false, agent: agent)));
    await t.pumpAndSettle();
    expect(find.text('Deny 1 · Ask first 1', findRichText: true), findsOneWidget);
    await pressPermission(t, 'Environments');
    expect(permissionControl(t, 'env_exec').value, 'auto');
    expect(permissionControl(t, 'env_exec').helperText, 'Global limit · Deny');
    expect(permissionControl(t, 'env_list').helperText, 'Global limit · Ask first');
    await setPermission(t, 'env_list', 'deny');
    // The profile's own block is stricter, so the global setting adds nothing.
    expect(permissionControl(t, 'env_list').helperText, isNull);
    expect(find.text('Deny 2', findRichText: true), findsOneWidget);
    await setPermission(t, 'env_exec', 'ask');
    expect(permissionControl(t, 'env_exec').helperText, 'Global limit · Deny');
    await setPermission(t, 'env_exec', 'auto');
    await filterPermissions(t, 'Denied', count: 2);
    expect(find.byKey(const ValueKey('env_exec')), findsOneWidget);
    await savePermissions(t);
    expect(session.api.agentWrites.single.agents.single.permissions, {
      'env_exec': 'auto',
      'env_list': 'deny',
    });
    expect(session.api.writes, isEmpty);
  });

  testWidgets('an agent profile resolves global skill rules by exact, source and root key', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(
      mode: 'auto',
      rules: {'skill:*': 'deny', 'skill:user:*': 'ask', 'skill:system': 'auto'},
    );
    await t.pumpWidget(_app(PermissionPage(session: session, skills: true, agent: _agent(session))));
    await t.pumpAndSettle();
    await searchPermissions(t, 'review');
    expect(permissionControl(t, 'skill:user').helperText, 'Global limit · Read only');
    expect(permissionControl(t, 'skill:system').helperText, isNot(contains('Global limit')));
    expect(permissionControl(t, 'skill:user').value, 'inherit');
  });

  testWidgets('an agent profile shows retry instead of counts without global data', (t) async {
    final session = _Session()..api.catalogOffline = true;
    await t.pumpWidget(_app(PermissionPage(session: session, skills: false, agent: _agent(session))));
    await t.pumpAndSettle();
    expect(find.text('Could not load permissions'), findsOneWidget);
    expect(find.byType(TRSelect<String>), findsNothing);
    expect(find.byType(TRDisclosureRow), findsNothing);
    session.api.catalogOffline = false;
    await t.tap(find.text('Retry'));
    await t.pumpAndSettle();
    expect(session.api.catalogReads, 2);
    expect(find.text('Environments'), findsOneWidget);
  });

  testWidgets('service scope changes and clears only its own rules', (t) async {
    final session = _Session();
    session.api.servers = [_server()];
    final outside = {
      '*': 'ask',
      'env_exec': 'deny',
      'skill:*': 'ask',
      'service:other:*': 'deny',
      'read:service:other:6c': 'auto',
    };
    session.api.current = ToolPolicy(
      mode: 'smart',
      rules: {...outside, _buy: 'ask', 'read:$_list': 'auto', 'service:demo:676f6e65': 'deny'},
      revision: 12,
    );
    await t.pumpWidget(_app(ServicePermissionLink(session: session, server: _server())));
    await t.pumpAndSettle();
    expect(find.text('3 exceptions'), findsOneWidget);
    await pressPermission(t, 'Permissions');
    expect(find.text('Environments'), findsNothing);
    expect(find.byKey(const ValueKey('*')), findsNothing);
    expect(permissionControl(t, _list).label, 'list');
    expect(permissionControl(t, _list).value, 'auto');
    // Without its own rule the service follows the overall default.
    expect(permissionControl(t, 'service:demo:*').items.first.label, 'Default · Ask first');
    expect(find.byType(TRDisclosureRow), findsNothing);
    expect(find.text('3 exceptions'), findsOneWidget);
    await pressPermission(t, 'Clear all exceptions');
    await setPermission(t, 'service:demo:*', 'deny');
    expect(session.api.writes, isEmpty);
    await savePermissions(t);
    expect(session.api.writes.single.toJson(), {
      'mode': 'smart',
      'rules': {...outside, 'service:demo:*': 'deny'},
      'revision': 12,
    });
    await setPermission(t, _buy, 'auto');
    await pressPermission(t, 'Clear all exceptions');
    expect(permissionControl(t, _buy).value, 'inherit');
    expect(permissionControl(t, 'service:demo:*').value, 'deny');
    expect(canSavePermissions(t), isFalse);
    expect(find.text('Clear all exceptions'), findsNothing);
  });

  testWidgets('a remembered read shows as Allow and goes away with its tool', (t) async {
    final session = _Session();
    session.api.servers = [_server()];
    session.api.current = ToolPolicy(mode: 'smart', rules: {'read:$_list': 'auto'}, revision: 2);
    await t.pumpWidget(_app(PolicySettings(session: session)));
    await t.pumpAndSettle();
    await pressPermission(t, 'Tool permissions');
    expect(find.text('Previous exceptions'), findsNothing);
    expect(find.text('Allow 1', findRichText: true), findsOneWidget);
    await pressPermission(t, 'demo');
    expect(permissionControl(t, _list).value, 'auto');
    await pressPermission(t, 'Clear exceptions');
    expect(permissionControl(t, _list).value, 'inherit');
    await leavePermissions(t);
    await pressPermission(t, 'Discard');
    expect(session.api.writes, isEmpty);
    await pressPermission(t, 'Tool permissions');
    await pressPermission(t, 'demo');
    expect(permissionControl(t, _list).value, 'auto');
    await setPermission(t, _list, 'inherit');
    await setPermission(t, _list, 'ask');
    await savePermissions(t);
    expect(session.api.writes.single.rules, {_list: 'ask'});
  });

  for (final (name, readOnly, rules, value) in [
    ('an exact rule wins over', true, {_list: 'ask'}, 'ask'),
    ('a write tool ignores', false, <String, String>{}, 'inherit'),
    ('an inherited block wins over', true, {'service:demo:*': 'deny'}, 'inherit'),
  ]) {
    testWidgets('$name a remembered read', (t) async {
      final session = _Session();
      session.api.servers = [_server(readOnly: readOnly)];
      session.api.current = ToolPolicy(mode: 'smart', rules: {...rules, 'read:$_list': 'auto'});
      await t.pumpWidget(_app(PermissionPage(session: session, skills: false)));
      await t.pumpAndSettle();
      expect(find.text('Previous exceptions'), findsNothing);
      await pressPermission(t, 'demo');
      expect(permissionControl(t, _list).value, value);
      await pressPermission(t, 'Clear exceptions');
      await savePermissions(t);
      expect(session.api.writes.single.rules, {
        for (final e in rules.entries)
          if (e.key != _list) e.key: e.value,
      });
    });
  }

  testWidgets('nothing is written before Save and leaving discards the draft', (t) async {
    final session = _Session();
    await t.pumpWidget(_app(PolicySettings(session: session)));
    await t.pumpAndSettle();
    await pressPermission(t, 'Tool permissions');
    expect(canSavePermissions(t), isFalse);
    await setPermission(t, '*', 'deny');
    await searchPermissions(t, 'env_exec');
    await setPermission(t, 'env_exec', 'auto');
    expect(session.api.writes, isEmpty);
    expect(canSavePermissions(t), isTrue);
    await leavePermissions(t);
    expect(find.text('Discard changes?'), findsOneWidget);
    await pressPermission(t, 'Cancel');
    expect(permissionControl(t, 'env_exec').value, 'auto');
    // Sidebar navigation leaves the route without popping this page.
    final exit = Future.value(session.settingsExits.check(SettingsDraft.permissions));
    await t.pumpAndSettle();
    await pressPermission(t, 'Discard');
    expect(await exit, isTrue);
    await leavePermissions(t);
    await pressPermission(t, 'Discard');
    expect(find.byType(PermissionModePicker), findsOneWidget);
    expect(session.api.writes, isEmpty);
    expect(await session.settingsExits.check(SettingsDraft.permissions), isTrue);
    await pressPermission(t, 'Tool permissions');
    expect(permissionControl(t, '*').value, 'inherit');
    expect(canSavePermissions(t), isFalse);
  });

  testWidgets('a newer global revision keeps the draft and is never overwritten', (t) async {
    final session = _Session();
    await t.pumpWidget(_app(PermissionPage(session: session, skills: false)));
    await t.pumpAndSettle();
    await setPermission(t, '*', 'deny');
    session.api.current = ToolPolicy(mode: 'ask', rules: {'fetch': 'deny'}, revision: 8);
    for (var attempt = 1; attempt <= 2; attempt++) {
      await savePermissions(t);
      expect(find.textContaining('Permissions changed. Reopen settings'), findsOneWidget);
      expect(permissionControl(t, '*').value, 'deny');
      expect(session.api.writes, hasLength(attempt));
      expect(session.api.writes.last.revision, 7);
      expect(session.api.current.rules, {'fetch': 'deny'});
    }
  });

  testWidgets('an agent permission conflict keeps the draft and writes nothing', (t) async {
    final session = _Session();
    await t.pumpWidget(
      _app(PermissionPage(session: session, skills: false, agent: _agent(session, {'fetch': 'ask'}))),
    );
    await t.pumpAndSettle();
    await setPermission(t, '*', 'deny');
    session.api.profiles = AgentProfiles(
      revision: 9,
      defaultId: 'a',
      agents: [
        session.api.profiles.agents.single.withPermissions({'fetch': 'deny'}),
      ],
    );
    await savePermissions(t);
    expect(find.textContaining('Unum changed this item'), findsOneWidget);
    expect(permissionControl(t, '*').value, 'deny');
    expect(canSavePermissions(t), isTrue);
    expect(session.api.agentWrites, isEmpty);
    expect(session.api.profiles.agents.single.permissions, {'fetch': 'deny'});
  });

  for (final skills in [false, true]) {
    testWidgets('clear all exceptions stays in its editor (skills=$skills)', (t) async {
      final session = _Session();
      const tools = {'*': 'ask', 'env_*': 'deny', 'env_exec': 'auto', 'read:service:other:6c': 'auto'};
      const skillRules = {'skill:*': 'ask', 'skill:user:*': 'deny', 'skill:user': 'auto'};
      session.api.current = ToolPolicy(mode: 'auto', rules: {...tools, ...skillRules}, revision: 4);
      await t.pumpWidget(_app(PermissionPage(session: session, skills: skills)));
      await t.pumpAndSettle();
      expect(find.text(skills ? '2 exceptions' : '3 exceptions'), findsOneWidget);
      await pressPermission(t, 'Clear all exceptions');
      expect(session.api.writes, isEmpty);
      await savePermissions(t);
      expect(
        session.api.writes.single.rules,
        skills ? {...tools, 'skill:*': 'ask'} : {'*': 'ask', ...skillRules},
      );
    });
  }

  test('catalog reads drop on every resource that changes tools or decisions', () async {
    final session = _Session();
    for (final resource in [
      'policy',
      'mcp',
      'capsules',
      'envs',
      'devices',
      'sessions',
      'features',
      'skills',
    ]) {
      await session.queries.fetch(Queries.policyTools);
      expect(session.queries.peek(Queries.policyTools), isNotNull);
      session.queries.changed(resource);
      expect(session.queries.peek(Queries.policyTools), isNull, reason: resource);
    }
  });

  testWidgets('Reset returns Ask without exceptions to Allow all only after confirmation', (tester) async {
    final session = _Session();
    await tester.pumpWidget(_app(PolicySettings(session: session)));
    await tester.pumpAndSettle();
    final reset = find.text('Allow all and clear rules', findRichText: true);
    final command = find.ancestor(of: reset, matching: find.byType(TRNavigationRow));
    expect(tester.widget<TRNavigationRow>(command).disclosure, isFalse);
    await tester.ensureVisible(reset);
    await tester.pumpAndSettle();
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(session.api.writes, isEmpty);
    expect(find.text('Allow all and remove exceptions?'), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Cancel')));
    await tester.pumpAndSettle();
    expect(session.api.writes, isEmpty);
    await tester.tap(reset);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Allow all')));
    await tester.pumpAndSettle();
    expect(session.api.writes.single.toJson(), {'mode': 'auto', 'rules': <String, String>{}, 'revision': 7});
    expect(reset, findsNothing);
    expect(find.text('Allow all'), findsOneWidget);
  });
}
