import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity;

import 'providers.dart';

typedef Json = Map<String, dynamic>;

/// Answers over real HTTP bodies, so tests check the wire and not a fake API.
class ConnectionServer {
  ConnectionServer({List<Json> providers = const [], (String, String)? model})
    : data = {
        ...providersJson([...providers], model: model),
        'presets': DemoBackend.presets,
      };
  final Json data;
  final calls = <(String, Json)>[];

  /// The next answers to a check, in order. The last one repeats.
  final checks = <FutureOr<(int, Json)>>[];
  final saves = <FutureOr<(int, Json)>>[];
  Object models = ['alpha', 'beta'];
  int _drafts = 0;

  static (int, Json) failure(int status, String code) => (status, {'error': 'server: $code', 'code': code});
  static (int, Json) checked(
    String id, {
    List<String> models = const ['alpha', 'beta'],
    String listing = 'ok',
  }) => (200, {'draft_id': id, 'models': models, 'listing': listing});

  List<Json> sent(String route) => [
    for (final (path, body) in calls)
      if (path == route) body,
  ];

  late final client = MockClient((request) async {
    final path = request.url.path;
    final route = '${request.method} $path';
    final body = request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Json;
    calls.add((route, body));
    http.Response reply(Object value, [int status = 200]) =>
        http.Response.bytes(utf8.encode(jsonEncode(value)), status, request: request);
    if (route.startsWith('POST /api/llm/connections/account/')) {
      return reply({
        'url': path.contains('codex') ? 'https://auth.openai.com/oauth' : 'https://claude.ai/oauth',
      });
    }
    if (route == 'POST /api/llm/connections/check') {
      final next = checks.isEmpty
          ? checked('draft-${++_drafts}')
          : await (checks.length > 1 ? checks.removeAt(0) : checks.first);
      return reply(next.$2, next.$1);
    }
    if (route == 'POST /api/settings/providers' && saves.isEmpty) {
      final list = data['providers'] as List;
      list.add(
        providerJson('added', name: body['name'] as String? ?? 'Added', kind: 'api_key', preset: 'groq'),
      );
      if (body['default_model'] != null) {
        data['default_model'] = {'provider': 'added', 'model': body['default_model']};
      }
    }
    if (path.endsWith('/models')) return reply(models);
    if (path.endsWith('/options')) {
      return reply({
        'efforts': ['low', 'high'],
        'default_effort': null,
      });
    }
    if (request.method != 'GET' && saves.isNotEmpty) {
      final next = await (saves.length > 1 ? saves.removeAt(0) : saves.first);
      return reply(next.$2, next.$1);
    }
    if (route == 'POST /api/setup') return reply({'token': 'token'});
    return reply(data);
  });
}

class ConnectionSession extends Fake implements AppSession {
  ConnectionSession(this.server);
  final ConnectionServer server;
  @override
  final settingsExits = SettingsExits();
  bool rejected = false;
  @override
  final activity = ActivityStore();
  @override
  late final CoreApi api = CoreApi(
    const CoreConfig(baseUrl: 'https://unum.example', token: 'session'),
    client: server.client,
    onMutation: (uri) => queries.mutation(uri),
  );
  @override
  late final SessionQueries queries = SessionQueries(api);
  @override
  Future<void> unauthorized() async => rejected = true;
}

/// Records the pages opened outside the app instead of launching a browser.
List<String> captureLinks(WidgetTester t) {
  final opened = <String>[];
  const channel = MethodChannel('plugins.flutter.io/url_launcher');
  t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'launch') opened.add((call.arguments as Map)['url'] as String);
    return true;
  });
  addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
  return opened;
}

Future<void> show(WidgetTester t, Widget child, {Size size = const Size(1100, 1400)}) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = size;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  if (child is ModelSettings) {
    final session = child.session;
    final path = Routes.settingsCategory(SettingsCategory.model);
    final router = GoRouter(
      initialLocation: path,
      routes: [
        GoRoute(
          path: path,
          builder: (_, _) => Scaffold(body: AppDensity(child: child)),
          routes: [
            GoRoute(
              path: ':id',
              builder: (_, state) => Scaffold(
                body: AppDensity(
                  child: ProviderSettingsPage(
                    session: session,
                    id: state.pathParameters['id']!,
                    leading: const SettingsUp(),
                  ),
                ),
              ),
              onExit: (_, _) => session.settingsExits.check(SettingsDraft.provider),
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await t.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        builder: (_, child) => TRFeedbackRegion(semanticLabel: 'Messages', child: child!),
      ),
    );
    await t.pumpAndSettle();
    return;
  }
  await t.pumpWidget(
    MaterialApp(
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      builder: (_, child) => TRFeedbackRegion(semanticLabel: 'Messages', child: child!),
      home: Scaffold(body: AppDensity(child: child)),
    ),
  );
  await t.pumpAndSettle();
}

final keyField = find.byKey(const ValueKey('provider-key'));
final addressField = find.byKey(const ValueKey('provider-address'));
final callbackField = find.byKey(const ValueKey('provider-callback'));
final modelSelect = find.byKey(const ValueKey('model-select'));
final modelId = find.byKey(const ValueKey('model-id'));

Finder input(Finder field) => find.descendant(of: field, matching: find.byType(EditableText));
String textOf(WidgetTester t, Finder field) => t.widget<EditableText>(input(field)).controller.text;
String? errorOf(WidgetTester t, Finder field) => t.widget<TRTextField>(field).errorText;

Future<void> type(WidgetTester t, Finder field, String value) async {
  await t.ensureVisible(field);
  await t.enterText(input(field), value);
  await t.pumpAndSettle();
}

Finder headerAction(String label) => find.byWidgetPredicate((w) => w is TRIconButton && w.label == label);

/// Presses the topmost control with this label.
Future<void> press(WidgetTester t, String label, {bool settle = true}) async {
  final action = headerAction(label);
  final all = action.evaluate().isNotEmpty ? action : find.text(label, findRichText: true);
  await t.ensureVisible(all.last);
  await t.pump();
  // An open menu can repeat a label of the form behind it.
  final target = all.hitTestable().last;
  await t.tap(target);
  settle ? await t.pumpAndSettle() : await t.pump();
}

Future<void> choose(WidgetTester t, String preset) async {
  final row = find.byKey(ValueKey('provider-$preset'));
  await Scrollable.ensureVisible(t.element(row), alignment: .5);
  await t.pumpAndSettle();
  await t.tap(row);
  await t.pumpAndSettle();
}

/// Opens the editor of the connection named "Mine" from the settings list.
Future<ConnectionServer> openProvider(
  WidgetTester t,
  Json provider, {
  (String, String)? model,
  List<Json> others = const [],
}) async {
  final server = ConnectionServer(providers: [provider, ...others], model: model);
  final session = ConnectionSession(server);
  addTearDown(session.queries.dispose);
  await show(t, ModelSettings(session: session));
  await t.tap(find.text('Mine').first);
  await t.pumpAndSettle();
  return server;
}

Json presetProvider({Json extra = const {}}) =>
    providerJson('p', name: 'Mine', kind: 'api_key', preset: 'groq', key: 'vault', extra: extra);
