import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/mcp_page.dart';
import 'package:unum_app/src/session.dart';

import 'permission_test_helpers.dart';

/// The MCP detail page saves its switch, permissions and connection together.
class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    activity.resources.reload = null;
  }
  @override
  final _Api api = _Api();
}

class _Api extends Fake implements CoreApi {
  final calls = <String>[];
  bool enabled = true, down = false, failEnable = false, failPolicy = false, failTest = false;

  /// Runs once, just before the next policy write arrives.
  void Function()? race;
  ToolPolicy current = ToolPolicy(mode: 'smart', rules: {'env_exec': 'deny'}, revision: 3);
  Map<String, dynamic> local = {
    'files': {
      'command': 'npx',
      'args': ['files'],
      'timeout': 9,
    },
    'other': {'command': 'uvx'},
  };
  final patches = <Map<String, dynamic>>[];
  bool checked = false, oldEnvd = false, supportsDisabledSave = true;

  @override
  Future<List<McpServerInfo>> mcpServers() async => [_server()];
  McpServerInfo _server() => McpServerInfo.fromJson({
    'id': 's',
    'name': 'shop',
    'title': 'Shop',
    'url': 'https://example.test/mcp',
    'auth': 'none',
    'enabled': enabled,
    'source': 'user',
    'status': !enabled
        ? 'disabled'
        : down
        ? 'error'
        : 'connected',
    'connection': down ? 'error' : 'connected',
    'last_error': down ? 'HTTP 503' : null,
    'tools': [
      {'name': 'buy', 'description': 'Buy items'},
    ],
  });
  @override
  Future<McpServerInfo> setMcpEnabled(String id, bool on) async {
    calls.add('enabled:$on');
    if (failEnable) throw const ApiException(503, 'Switch failed');
    enabled = on;
    return _server();
  }

  @override
  Future<McpServerInfo> refreshMcp(String id) async {
    calls.add('refresh');
    return _server();
  }

  @override
  Future<ToolPolicy> policy() async => current;
  @override
  Future<ToolPolicy> savePolicy(ToolPolicy next) async {
    calls.add('policy');
    race?.call();
    race = null;
    if (failPolicy) throw const ApiException(503, 'Policy failed');
    if (next.revision != current.revision) throw const ApiException(400, 'Permissions changed.');
    return current = ToolPolicy(mode: next.mode, rules: next.rules, revision: next.revision + 1);
  }

  @override
  Future<List<PolicyTool>> policyTools() async => policyCatalog(current, servers: [_server()]);
  @override
  Future<List<PodSummary>> toolCapsules() async => [];

  List<Map<String, dynamic>> get _status => [
    for (final e in local.entries)
      {
        'name': e.key,
        'transport': 'stdio',
        'state': e.value['enabled'] == false ? 'off' : 'ready',
        'tools': 0,
        if (e.value['enabled'] == false && checked) 'tool_names': ['read'],
      },
  ];
  @override
  Future<List<EnvInfo>> envs() async => [
    EnvInfo.fromJson({
      'name': 'pc',
      'display_name': 'Desk',
      'enabled': true,
      'state': 'connected',
      'mcp_config': true,
      'mcp_servers': _status,
    }),
  ];
  @override
  Future<LocalMcpConfig> envMcp(String env) async => LocalMcpConfig.fromJson({
    'servers': local,
    'status': _status,
    'writable': true,
    'supports_disabled_save': supportsDisabledSave,
  });
  @override
  Future<LocalMcpConfig> updateEnvMcp(
    String env, {
    Map<String, dynamic> set = const {},
    List<String> remove = const [],
    List<String> refresh = const [],
    bool allowErrors = false,
  }) async {
    if (refresh.isNotEmpty) {
      calls.add('refresh');
      checked = !oldEnvd;
      return envMcp(env);
    }
    patches.add({'set': set, 'remove': remove, 'allow': allowErrors});
    if (failTest && !allowErrors) throw const ApiException(400, 'files: Command or folder not found: nope');
    return _apply(env, set, remove);
  }

  @override
  Future<LocalMcpConfig> saveDisabledMcp(
    String env, {
    required Map<String, dynamic> set,
    List<String> remove = const [],
  }) async {
    patches.add({'set': set, 'remove': remove, 'disabledSave': true});
    return _apply(env, set, remove);
  }

  Future<LocalMcpConfig> _apply(String env, Map<String, dynamic> set, List<String> remove) {
    local = {
      for (final e in local.entries)
        if (!remove.contains(e.key)) e.key: e.value,
      ...set,
    };
    return envMcp(env);
  }
}

void main() {
  final buy = serviceToolKey('service:s:', 'buy');

  Future<_Session> open(WidgetTester t, String id, [void Function(_Api)? setUp]) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1000, 1600);
    addTearDown(t.view.reset);
    final session = _Session();
    setUp?.call(session.api);
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        builder: (_, child) => TRFeedbackRegion(semanticLabel: 'Notifications', child: child!),
        home: Scaffold(
          body: McpDetail(session: session, id: id),
        ),
      ),
    );
    await t.pumpAndSettle();
    return session;
  }

  AppLocalizations words(WidgetTester t) => t.element(find.byType(McpDetail)).l10n;
  TRNavigationRow row(WidgetTester t, String label) =>
      t.widget<TRNavigationRow>(find.widgetWithText(TRNavigationRow, label));
  bool isOn(WidgetTester t) => t.widget<TRSwitch>(find.byType(TRSwitch)).checked!;
  Future<void> toggle(WidgetTester t) async {
    await t.tap(find.text(words(t).mcpUseService));
    await t.pumpAndSettle();
  }

  Future<void> deny(WidgetTester t) async {
    await pressPermission(t, words(t).settingsPolicy);
    expect(permissionSave(), findsNothing);
    await setPermission(t, buy, 'deny');
    await leavePermissions(t);
  }

  Future<void> type(WidgetTester t, String label, String text) async {
    await t.enterText(
      find.descendant(
        of: find.byWidgetPredicate((w) => w is TRTextField && w.label == label),
        matching: find.byType(EditableText),
      ),
      text,
    );
    await t.pumpAndSettle();
  }

  testWidgets('nothing is written before Save, and leaving asks about the whole draft', (t) async {
    final session = await open(t, 's');
    expect(canSavePermissions(t), isFalse);
    await deny(t);
    await toggle(t);
    expect(session.api.calls, isEmpty);
    expect(canSavePermissions(t), isTrue);
    expect(row(t, words(t).commonRemove).onPressed, isNull);
    final exit = Future.value(session.settingsExits.check(SettingsDraft.mcp));
    await t.pumpAndSettle();
    await pressPermission(t, 'Discard');
    expect(await exit, isTrue);
    // Restoring the saved values leaves nothing to save.
    await toggle(t);
    await pressPermission(t, words(t).settingsPolicy);
    await setPermission(t, buy, 'inherit');
    await leavePermissions(t);
    expect(canSavePermissions(t), isFalse);
    expect(session.api.calls, isEmpty);
  });

  for (final on in [true, false]) {
    testWidgets('permissions apply ${on ? 'before turning on' : 'after turning off'}', (t) async {
      final session = await open(t, 's', (api) => api.enabled = !on);
      await toggle(t);
      await deny(t);
      await savePermissions(t);
      expect(session.api.calls, on ? ['policy', 'enabled:true'] : ['enabled:false', 'policy']);
      expect(session.api.current.rules, {'env_exec': 'deny', buy: 'deny'});
      expect(session.api.enabled, on);
      expect(canSavePermissions(t), isFalse);
    });
  }

  testWidgets('a failed half stays in the draft and only it is retried', (t) async {
    final session = await open(
      t,
      's',
      (api) => api
        ..enabled = false
        ..failEnable = true,
    );
    await toggle(t);
    await deny(t);
    await savePermissions(t);
    expect(find.text('Switch failed'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(isOn(t), isTrue);
    expect(session.api.enabled, isFalse);
    session.api
      ..failEnable = false
      ..calls.clear();
    await savePermissions(t);
    expect(session.api.calls, ['enabled:true']);
    expect(find.text('Switch failed'), findsNothing);
  });

  testWidgets('failed permissions never turn the service on', (t) async {
    final session = await open(
      t,
      's',
      (api) => api
        ..enabled = false
        ..failPolicy = true,
    );
    await toggle(t);
    await deny(t);
    await savePermissions(t);
    expect(session.api.calls, ['policy']);
    expect(session.api.enabled, isFalse);
    expect(canSavePermissions(t), isTrue);
  });

  testWidgets('unrelated global rules merge, even during the write', (t) async {
    final session = await open(t, 's');
    await deny(t);
    final api = session.api;
    api.current = ToolPolicy(mode: 'ask', rules: {'fetch': 'ask'}, revision: 4);
    api.race = () => api.current = ToolPolicy(mode: 'ask', rules: {'fetch': 'deny'}, revision: 5);
    await savePermissions(t);
    expect(api.calls, ['policy', 'policy']);
    expect(api.current.toJson(), {
      'mode': 'ask',
      'rules': {'fetch': 'deny', buy: 'deny'},
      'revision': 6,
    });
  });

  testWidgets('rules of this service changed elsewhere are a conflict', (t) async {
    final session = await open(t, 's');
    await deny(t);
    session.api.current = ToolPolicy(mode: 'smart', rules: {'service:s:*': 'ask'}, revision: 4);
    await savePermissions(t);
    expect(find.textContaining('Unum changed this item'), findsOneWidget);
    expect(session.api.calls, isEmpty);
    expect(canSavePermissions(t), isTrue);
  });

  testWidgets('a service that is off can be edited and checked without turning on', (t) async {
    final session = await open(t, 's', (api) => api.enabled = false);
    final l = words(t);
    final api = session.api;
    await pressPermission(t, l.mcpCheck);
    expect(find.text(l.mcpFoundTools(1)), findsOneWidget);
    await deny(t);
    await savePermissions(t);
    expect(api.calls, ['refresh', 'policy']);
    expect(api.current.rules[buy], 'deny');
    api.down = true;
    await pressPermission(t, l.mcpCheck);
    expect(find.text(l.mcpCouldNotConnect), findsOneWidget);
    expect(isOn(t), isFalse);
    expect(api.enabled, isFalse);
    // The tools stay known, and so do their rules.
    await pressPermission(t, l.settingsPolicy);
    expect(permissionControl(t, buy).value, 'deny');
  });

  for (final old in [false, true]) {
    testWidgets(
      'checking a local service that is off ${old ? 'needs a newer envd' : 'reports its tool count'}',
      (t) async {
        final session = await open(t, 'pc~files', (api) {
          api.oldEnvd = old;
          api.local['files']['enabled'] = false;
        });
        final l = words(t);
        await pressPermission(t, l.mcpCheck);
        expect(session.api.calls, ['refresh']);
        expect(session.api.patches, isEmpty);
        expect(find.text(old ? l.mcpCheckNeedsUpdate : l.mcpFoundTools(1)), findsOneWidget);
        expect(find.text(l.mcpToolsLabel), findsNothing);
        expect(isOn(t), isFalse);
        // An unsaved connection cannot be checked.
        await type(t, l.mcpCommand, 'bunx');
        expect(row(t, l.mcpCheck).onPressed, isNull);
      },
    );
  }

  testWidgets('a missing command blocks a pending switch until corrected', (t) async {
    final session = await open(t, 'pc~files');
    final l = words(t);
    await toggle(t);
    expect(canSavePermissions(t), isTrue);
    await type(t, l.mcpCommand, ' ');
    expect(find.text(l.mcpCommandNeeded), findsOneWidget);
    expect(canSavePermissions(t), isFalse);
    await type(t, l.mcpCommand, 'bunx');
    expect(find.text(l.mcpCommandNeeded), findsNothing);
    expect(canSavePermissions(t), isTrue);
    expect(session.api.patches, isEmpty);
  });

  testWidgets('a local service saves its switch and connection in one write', (t) async {
    final session = await open(t, 'pc~files');
    await toggle(t);
    await type(t, words(t).mcpCommand, 'bunx');
    expect(session.api.patches, isEmpty);
    await savePermissions(t);
    expect(session.api.patches, [
      {
        'set': {
          'files': {
            'timeout': 9,
            'command': 'bunx',
            'args': ['files'],
            'enabled': false,
          },
        },
        'remove': <String>[],
        'disabledSave': true,
      },
    ]);
    expect(canSavePermissions(t), isFalse);
  });

  testWidgets('a failed connection test keeps the draft and can be saved anyway', (t) async {
    final session = await open(t, 'pc~files', (api) => api.failTest = true);
    final l = words(t);
    await type(t, l.mcpCommand, 'nope');
    await savePermissions(t);
    expect(find.text(l.mcpCouldNotConnect), findsOneWidget);
    expect(session.api.local['files']['command'], 'npx');
    expect(canSavePermissions(t), isTrue);
    await pressPermission(t, l.mcpSaveAnyway);
    expect(session.api.patches.first['allow'], isFalse);
    expect(session.api.patches.last['disabledSave'], isTrue);
    expect(session.api.local['files']['enabled'], isFalse);
    expect(isOn(t), isFalse);
    expect(session.api.local['files']['command'], 'nope');
    expect(canSavePermissions(t), isFalse);
  });

  testWidgets('unsupported environments never offer saving after a failed test', (t) async {
    final session = await open(
      t,
      'pc~files',
      (api) => api
        ..supportsDisabledSave = false
        ..failTest = true,
    );
    final l = words(t);
    await type(t, l.mcpCommand, 'nope');
    await savePermissions(t);
    expect(find.text(l.mcpCouldNotConnect), findsOneWidget);
    expect(find.text(l.mcpSaveAnyway), findsNothing);
    expect(session.api.patches.single['allow'], isFalse);
  });

  testWidgets('disabled edits recheck support before writing', (t) async {
    final session = await open(t, 'pc~files', (api) => api.local['files']['enabled'] = false);
    final l = words(t);
    await type(t, l.mcpCommand, 'bunx');
    session.api.supportsDisabledSave = false;
    await savePermissions(t);
    expect(find.text(l.mcpDisabledUnsupported), findsOneWidget);
    expect(session.api.patches, isEmpty);
    expect(canSavePermissions(t), isTrue);
  });

  testWidgets('switch-only changes still work without disabled save support', (t) async {
    final session = await open(t, 'pc~files', (api) => api.supportsDisabledSave = false);
    await toggle(t);
    await savePermissions(t);
    expect(session.api.patches.single['allow'], isTrue);
    expect(session.api.local['files']['enabled'], isFalse);
  });

  testWidgets('a taken name or a connection changed elsewhere is never overwritten', (t) async {
    final session = await open(t, 'pc~files');
    final l = words(t);
    await type(t, l.commonName, 'other');
    await savePermissions(t);
    expect(find.text(l.mcpNameTaken), findsOneWidget);
    await type(t, l.commonName, 'files');
    await type(t, l.mcpCommand, 'bunx');
    session.api.local = {
      ...session.api.local,
      'files': {'command': 'deno'},
    };
    await savePermissions(t);
    expect(find.textContaining('Unum changed this item'), findsOneWidget);
    expect(session.api.patches, isEmpty);
  });
}
