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

  @override
  Future<List<McpServerInfo>> mcpServers() async => [];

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
    return current = next;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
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
    await pressPermission(t, 'Set all');
    await pressPermission(t, 'Off');
    expect(permissionControl(t, 'skill:*').value, 'deny');
    await t.enterText(find.byType(EditableText), 'review');
    await t.pumpAndSettle();
    expect(permissionControl(t, 'skill:system').items.map((i) => i.value), ['inherit', 'ask', 'deny']);
    await setPermission(t, 'skill:user', 'auto');
    await reviewPermissions(t, 2);
    expect(session.api.writes, isEmpty);
    await pressPermission(t, 'Apply');
    expect(session.api.writes.single.toJson(), {
      'mode': 'smart',
      'rules': {...tools, 'skill:*': 'deny', 'skill:user': 'auto'},
      'revision': 9,
    });
    expect(permissionControl(t, 'skill:user').value, 'auto');
    expect(find.text('Apply (2)'), findsNothing);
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
    await reviewPermissions(t, 2);
    await pressPermission(t, 'Apply');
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
            ? ServicePermissions(
                session: session,
                server: McpServerInfo.fromJson({
                  'id': 'demo',
                  'name': 'demo',
                  'title': 'Demo',
                  'url': 'https://example.test',
                  'auth': 'none',
                  'enabled': true,
                  'source': 'user',
                  'status': 'connected',
                  'tools': [],
                }),
              )
            : PolicySettings(session: session);
        await tester.pumpWidget(_app(editor));
        await tester.pumpAndSettle();
        if (service) {
          expect(find.byType(TRDisclosureRow), findsOneWidget);
          await tester.tap(find.byType(TRDisclosureRow));
          await tester.pumpAndSettle();
        }
        String? value() => service
            ? tester.widget<TRSelect<String>>(find.byType(TRSelect<String>)).value
            : tester.widget<PermissionModePicker>(find.byType(PermissionModePicker)).value;
        expect(value(), service ? 'inherit' : 'ask');
        expect(find.byType(SettingsErrorState), findsOneWidget);
        expect(find.text('Policy unavailable'), findsOneWidget);
        session.api.offline = false;
        session.api.current = ToolPolicy(mode: 'smart', rules: {'service:demo:*': 'deny'}, revision: 8);
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsErrorState), findsNothing);
        expect(value(), service ? 'deny' : 'smart');
        expect(session.api.writes, isEmpty);
      },
    );
  }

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
