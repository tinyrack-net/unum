import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/policy_page.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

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
  bool offline = false;
  final writes = <ToolPolicy>[];

  @override
  Future<ToolPolicy> policy() async {
    if (offline) throw const ApiException(503, 'Policy unavailable');
    return current;
  }

  @override
  Future<ToolPolicy> savePolicy(ToolPolicy next) async {
    writes.add(next);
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
    final advanced = find.text('Advanced permissions');
    await tester.ensureVisible(advanced);
    await tester.pumpAndSettle();
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final reset = find.text('Reset permissions');
    await tester.ensureVisible(reset);
    await tester.pumpAndSettle();
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(session.api.writes, isEmpty);
    await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: reset));
    await tester.pumpAndSettle();
    expect(session.api.writes.single.toJson(), {'mode': 'auto', 'rules': <String, String>{}, 'revision': 7});
    expect(
      tester.widget<TRButton>(find.ancestor(of: reset, matching: find.byType(TRButton))).onPressed,
      isNull,
    );
  });
}
