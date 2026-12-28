import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/agent_permissions.dart';
import 'package:unum_app/src/pages/permission_editor.dart';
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
  Future<CapsulePage> capsulePage({String q = '', String? cursor, String? id}) async => cursor == null
      ? const CapsulePage([PodSummary('view', 'Dashboard', 1, hasView: true)], 'next')
      : const CapsulePage([
          PodSummary('tools', 'Calendar', 1, tools: ['today']),
        ]);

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

PermissionPage _profile(
  _Session session,
  Map<String, String> rules, {
  bool skills = false,
  ValueChanged<Map<String, String>>? onDraft,
}) => PermissionPage(
  session: session,
  scope: skills ? PermissionScope.skills : PermissionScope.tools,
  profile: true,
  agentName: 'Reviewer',
  policy: ToolPolicy(mode: 'auto', rules: rules),
  onDraft: onDraft ?? (_) {},
);

Widget _app(Widget body) => MaterialApp(
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(body: body),
);

void main() {
  const legacy = {
    'capsule_*': 'ask',
    'capsule_edit': 'deny',
    'capsule__tools__today': 'auto',
    'skill:*': 'deny',
  };
  testWidgets('capsule permissions span library pages and keep legacy tool rules', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(mode: 'smart', rules: legacy, revision: 7);
    await t.pumpWidget(_app(PolicySettings(session: session)));
    await t.pumpAndSettle();
    await pressPermission(t, 'Capsule permissions');
    for (final action in ['read', 'create', 'edit', 'delete', 'run', 'personal', 'credential']) {
      expect(permissionControl(t, 'capsule:$action').value, 'inherit');
    }
    expect(find.textContaining('Ask approves only this version'), findsOneWidget);
    expect(find.textContaining('send stored data to external sites'), findsOneWidget);
    expect(find.textContaining('Vault'), findsWidgets);
    for (final removed in ['internet', 'browser']) {
      expect(find.byKey(ValueKey('capsule:$removed')), findsNothing);
    }
    expect(permissionControl(t, 'capsule:run').items.first.label, 'Inherit · Smart');
    await setPermission(t, 'capsule:run', 'ask');
    expect(permissionControl(t, 'capsule:run').items.first.label, 'Inherit · Smart');
    await pressPermission(t, 'Dashboard');
    expect(find.byKey(const ValueKey('capsule:create:view')), findsNothing);
    expect(permissionControl(t, 'capsule:run:view').items.first.label, 'Inherit · Ask');
    await setPermission(t, 'capsule:credential:view', 'deny');
    await pressPermission(t, 'Calendar');
    await setPermission(t, 'capsule:run:tools', 'auto');
    await savePermissions(t);
    expect(session.api.writes.single.rules, {
      ...legacy,
      'capsule:run': 'ask',
      'capsule:credential:view': 'deny',
      'capsule:run:tools': 'auto',
    });
    await leavePermissions(t);
    await pressPermission(t, 'Tool permissions');
    await pressPermission(t, 'Clear all exceptions');
    await savePermissions(t);
    expect(session.api.writes.last.rules, {
      'skill:*': 'deny',
      'capsule:run': 'ask',
      'capsule:credential:view': 'deny',
      'capsule:run:tools': 'auto',
    });
  });

  testWidgets('agent capsule rules inherit global limits and only change the agent draft', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(
      mode: 'auto',
      rules: {'capsule:run': 'deny', 'capsule:run:view': 'auto'},
    );
    Map<String, String>? draft;
    await t.pumpWidget(
      _app(
        PermissionLinks(
          session: session,
          profile: true,
          agentName: 'Reviewer',
          policy: ToolPolicy(mode: 'auto', rules: legacy),
          disabled: false,
          onDraft: (v) => draft = v,
        ),
      ),
    );
    await t.pumpAndSettle();
    await pressPermission(t, 'Capsule permissions');
    expect(find.text('Reviewer'), findsOneWidget);
    await filterPermissions(t, 'Block', count: 2);
    expect(find.byKey(const ValueKey('capsule:run:view')), findsNothing);
    await setPermission(t, 'capsule:run:tools', 'ask');
    expect(draft, {...legacy, 'capsule:run:tools': 'ask'});
    expect(session.api.writes, isEmpty);
    expect(permissionSave(), findsNothing);
  });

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

  test('extended tools use exact, parent, group, wildcard and mode in order', () {
    for (final MapEntry(key: tool, value: parent) in extendedPermissions.entries) {
      final group = tool == 'agent_read' ? 'instructions_*' : 'browser_*';
      String decision(Map<String, String> rules) =>
          policyCatalog(ToolPolicy(mode: 'auto', rules: rules, revision: 1))
              .singleWhere((t) => t.key == tool)
              .global;
      expect(decision({}), 'auto');
      expect(decision({'*': 'ask'}), 'ask');
      expect(decision({'*': 'ask', group: 'deny'}), 'deny');
      expect(decision({group: 'deny', parent: 'ask'}), 'ask');
      expect(decision({parent: 'deny', tool: 'auto'}), 'auto');
      expect(decision({parent: 'auto', tool: 'deny'}), 'deny');
    }
  });

  test('tool-specific patterns and legacy service rules precede the profile default', () {
    expect(inheritedToolRule({'browser_click': 'deny', 'browser_sel*': 'ask'}, 'browser_select'), 'ask');
    expect(inheritedToolRule({'browser_click': 'deny', 'browser_*': 'auto'}, 'browser_select'), 'deny');
    expect(inheritedToolRule({'*': 'deny'}, 'tool_search'), isNull);
    const name = 'mcp__demo__list';
    final rules = {'*': 'deny', name: 'auto'};
    String? inherited() => inheritedToolRule(rules, 'service:demo:123', advertised: name);
    expect(inherited(), 'auto');
    rules['service:demo'] = 'ask';
    expect(inherited(), 'ask');
    rules['service:demo:*'] = 'deny';
    expect(inherited(), 'deny');
    rules['service:demo:1*'] = 'auto';
    expect(inherited(), 'auto');
  });

  testWidgets('every browser confirmation has its own permission', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(mode: 'auto', rules: {}, revision: 3);
    await t.pumpWidget(_app(PermissionPage(session: session)));
    await t.pumpAndSettle();
    await pressPermission(t, 'Browser');
    for (final key in [
      'browser_click',
      'browser_dialog',
      'browser_resolve',
      'browser_blockers',
      'browser_select',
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

  testWidgets('derived browser actions show inherited permissions', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(
      mode: 'auto',
      rules: {'browser_click': 'deny', 'browser_snapshot': 'ask'},
      revision: 3,
    );
    await t.pumpWidget(_app(PermissionPage(session: session)));
    await t.pumpAndSettle();
    await pressPermission(t, 'Browser');
    String inherited(String key) => permissionControl(t, key).items.first.label;
    expect(inherited('browser_dialog'), 'Inherit · Block');
    expect(inherited('browser_select'), 'Inherit · Block');
    expect(inherited('browser_resolve'), 'Inherit · Block');
    expect(inherited('browser_blockers'), 'Inherit · Ask');
    expect(inherited('browser_wait'), 'Inherit · Ask');
    expect(inherited('browser_type'), 'Inherit · Allow');
    await setPermission(t, 'browser_select', 'ask');
    await savePermissions(t);
    expect(session.api.writes.single.rules, {
      'browser_click': 'deny',
      'browser_snapshot': 'ask',
      'browser_select': 'ask',
    });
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

  testWidgets('permissions show refresh errors alongside cached values and retry reads', (tester) async {
    final session = _Session();
    await session.queries.fetch(Queries.policy);
    session.api.offline = true;
    await tester.pumpWidget(_app(PolicySettings(session: session)));
    await tester.pumpAndSettle();
    String? value() => tester.widget<PermissionModePicker>(find.byType(PermissionModePicker)).value;
    expect(value(), 'ask');
    expect(find.byType(SettingsErrorState), findsOneWidget);
    expect(find.text('Policy unavailable'), findsOneWidget);
    session.api.offline = false;
    session.api.current = ToolPolicy(mode: 'smart', rules: {}, revision: 8);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsErrorState), findsNothing);
    expect(value(), 'smart');
    expect(session.api.writes, isEmpty);
  });

  testWidgets('an unknown server tool appears under its key, a new group too', (t) async {
    final session = _Session();
    session.api.extra = [policyTool('env_teleport', 'env_*'), policyTool('orbit_scan', 'orbit_*')];
    await t.pumpWidget(_app(PermissionPage(session: session)));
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

  testWidgets('clearing a wildcard reveals Block without replacing exact rules', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(mode: 'deny', rules: {'*': 'auto', 'env_list': 'ask'});
    await t.pumpWidget(_app(PermissionPage(session: session)));
    await t.pumpAndSettle();
    expect(permissionControl(t, '*').value, 'auto');
    await setPermission(t, '*', 'inherit');
    await filterPermissions(t, 'Block');
    expect(find.byKey(const ValueKey('env_exec')), findsOneWidget);
    expect(find.byKey(const ValueKey('env_list')), findsNothing);
    await savePermissions(t);
    final saved = ToolPolicy.fromJson(session.api.writes.single.toJson());
    expect(saved.mode, 'deny');
    expect(saved.rules, {'env_list': 'ask'});
    final catalog = {for (final tool in policyCatalog(saved)) tool.key: tool.global};
    expect(catalog['env_exec'], 'deny');
    expect(catalog['env_list'], 'ask');
  });

  testWidgets('environment services belong to Environments and inherit its rule', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(mode: 'auto', rules: {'*': 'ask', 'env_*': 'deny'}, revision: 3);
    await t.pumpWidget(_app(PermissionPage(session: session)));
    await t.pumpAndSettle();
    expect(find.text('Default permission: Block', findRichText: true), findsOneWidget);
    await pressPermission(t, 'Environments');
    expect(permissionControl(t, 'env_service:*').value, 'inherit');
    expect(permissionControl(t, 'env_service:*').items.first.label, 'Inherit · Block');
    await setPermission(t, 'env_service:*', 'ask');
    expect(find.text('Default permission: Block · Ask 1', findRichText: true), findsOneWidget);
    await savePermissions(t);
    expect(session.api.writes.single.rules, {'*': 'ask', 'env_*': 'deny', 'env_service:*': 'ask'});
  });

  testWidgets('profile controls keep explicit overrides distinct from inheritance', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(mode: 'auto', rules: {'env_exec': 'deny', 'env_list': 'ask'});
    Map<String, String>? draft;
    await t.pumpWidget(_app(_profile(session, {'env_exec': 'auto'}, onDraft: (v) => draft = v)));
    await t.pumpAndSettle();
    expect(find.text('Allow 1', findRichText: true), findsOneWidget);
    await pressPermission(t, 'Environments');
    expect(permissionControl(t, 'env_exec').value, 'auto');
    expect(permissionControl(t, 'env_exec').helperText, isNull);
    expect(permissionControl(t, 'env_exec').items.first.label, 'Inherit · Block');
    await setPermission(t, 'env_exec', 'inherit');
    expect(draft, isEmpty);
    await setPermission(t, '*', 'auto');
    expect(permissionControl(t, 'env_exec').items.first.label, 'Inherit · Allow');
    await setPermission(t, 'env_exec', 'auto');
    expect(draft, {'*': 'auto', 'env_exec': 'auto'});
    await setPermission(t, 'env_*', 'deny');
    await setPermission(t, 'env_exec', 'ask');
    expect(permissionControl(t, 'env_exec').items.first.label, 'Inherit · Block');
    await filterPermissions(t, 'Block');
    expect(find.byKey(const ValueKey('env_exec')), findsNothing);
    expect(find.byKey(const ValueKey('env_list')), findsOneWidget);
    expect(permissionSave(), findsNothing);
    expect(draft, {'*': 'auto', 'env_*': 'deny', 'env_exec': 'ask'});
    expect(session.api.writes, isEmpty);
  });

  testWidgets('an agent profile resolves global skill rules by exact, source and root key', (t) async {
    final session = _Session();
    session.api.current = ToolPolicy(
      mode: 'auto',
      rules: {'skill:*': 'deny', 'skill:user:*': 'ask', 'skill:system': 'auto'},
    );
    await t.pumpWidget(_app(_profile(session, {}, skills: true)));
    await t.pumpAndSettle();
    await searchPermissions(t, 'review');
    expect(permissionControl(t, 'skill:user').items.first.label, 'Inherit · Read only');
    expect(permissionControl(t, 'skill:system').items.first.label, 'Inherit · Read only');
    await setPermission(t, 'skill:user', 'auto');
    expect(
      permissionControl(t, 'skill:user').items.singleWhere((i) => i.value == 'auto').label,
      'Read and write',
    );
    await setPermission(t, 'skill:user', 'inherit');
    expect(permissionControl(t, 'skill:user').value, 'inherit');
  });

  testWidgets('an agent profile shows retry instead of counts without global data', (t) async {
    final session = _Session()..api.catalogOffline = true;
    await t.pumpWidget(_app(_profile(session, {})));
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
    Map<String, String>? draft;
    await t.pumpWidget(
      _app(
        PermissionLinks(
          session: session,
          service: _server(),
          policy: session.api.current,
          disabled: false,
          onDraft: (v) => draft = v,
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('3 exceptions'), findsOneWidget);
    await pressPermission(t, 'Permissions');
    expect(find.text('Environments'), findsNothing);
    expect(find.byKey(const ValueKey('*')), findsNothing);
    expect(permissionControl(t, _list).label, 'list');
    expect(permissionControl(t, _list).value, 'auto');
    // Without its own rule the service follows the overall default.
    expect(permissionControl(t, 'service:demo:*').items.first.label, 'Inherit · Ask');
    expect(find.byType(TRDisclosureRow), findsNothing);
    expect(find.text('3 exceptions'), findsOneWidget);
    await pressPermission(t, 'Clear all exceptions');
    await setPermission(t, 'service:demo:*', 'deny');
    expect(permissionSave(), findsNothing);
    expect(draft, {...outside, 'service:demo:*': 'deny'});
    await setPermission(t, _buy, 'auto');
    await pressPermission(t, 'Clear all exceptions');
    expect(permissionControl(t, _buy).value, 'inherit');
    expect(permissionControl(t, 'service:demo:*').value, 'deny');
    expect(session.api.writes, isEmpty);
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
      await t.pumpWidget(_app(PermissionPage(session: session)));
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
    await t.pumpWidget(_app(PermissionPage(session: session)));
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

  for (final skills in [false, true]) {
    testWidgets('clear all exceptions stays in its editor (skills=$skills)', (t) async {
      final session = _Session();
      const tools = {'*': 'ask', 'env_*': 'deny', 'env_exec': 'auto', 'read:service:other:6c': 'auto'};
      const skillRules = {'skill:*': 'ask', 'skill:user:*': 'deny', 'skill:user': 'auto'};
      session.api.current = ToolPolicy(mode: 'auto', rules: {...tools, ...skillRules}, revision: 4);
      await t.pumpWidget(
        _app(
          PermissionPage(session: session, scope: skills ? PermissionScope.skills : PermissionScope.tools),
        ),
      );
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

  testWidgets('Reset returns Ask without exceptions to Allow only after confirmation', (tester) async {
    final session = _Session();
    await tester.pumpWidget(_app(PolicySettings(session: session)));
    await tester.pumpAndSettle();
    final reset = find.text('Allow and clear rules', findRichText: true);
    final command = find.ancestor(of: reset, matching: find.byType(TRNavigationRow));
    expect(tester.widget<TRNavigationRow>(command).disclosure, isFalse);
    await tester.ensureVisible(reset);
    await tester.pumpAndSettle();
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(session.api.writes, isEmpty);
    expect(find.text('Allow and remove exceptions?'), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Cancel')));
    await tester.pumpAndSettle();
    expect(session.api.writes, isEmpty);
    await tester.tap(reset);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Allow')));
    await tester.pumpAndSettle();
    expect(session.api.writes.single.toJson(), {'mode': 'auto', 'rules': <String, String>{}, 'revision': 7});
    expect(reset, findsNothing);
    expect(find.text('Allow'), findsOneWidget);
  });
}
