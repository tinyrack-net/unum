import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/chat/model_picker.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/settings_page.dart';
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
  bool offline = false;
  String model = 'first';
  final writes = <ModelChoice>[];

  @override
  Future<LlmProviders> providers() async {
    if (offline) throw const ApiException(503, 'Providers unavailable');
    return LlmProviders.fromJson({
      'default_id': 'demo',
      'presets': [],
      'providers': [
        {
          'id': 'demo',
          'name': 'Demo provider',
          'preset': 'openai',
          'base_url': 'https://example.test',
          'model': model,
          'key_source': 'none',
          'header_names': [],
        },
      ],
    });
  }

  @override
  Future<List<String>> providerModels(String id) async => ['first', 'second'];

  @override
  Future<LlmProviders> setDefaultModel(String id, String model) async {
    writes.add((provider: id, model: model));
    throw const ApiException(503, 'Default not saved');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Widget _app(_Session session) => MaterialApp(
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(body: ModelSettings(session: session)),
);

void main() {
  testWidgets('one provider stays searchable without repeated row metadata', (t) async {
    final session = _Session();
    await t.pumpWidget(_app(session));
    await t.pumpAndSettle();
    final select = t.widget<TRSelect<ModelChoice>>(find.byType(TRSelect<ModelChoice>));
    expect(select.items.map((item) => item.label), ['first', 'second']);
    for (final item in select.items) {
      expect(item.description, isNull);
      expect(item.leading, isNull);
      expect(select.filter!(item, 'DEMO PROVIDER'), isTrue);
    }
    expect(select.filter!(select.items.first, 'second'), isFalse);
  });
  testWidgets('Provider refresh failure retains cached connections and retries the read', (tester) async {
    final session = _Session();
    await session.queries.fetch(Queries.providers);
    session.api.offline = true;
    await tester.pumpWidget(_app(session));
    await tester.pumpAndSettle();
    ModelSelect select() => tester.widget<ModelSelect>(find.byType(ModelSelect));
    expect(select().value, (provider: 'demo', model: 'first'));
    expect(find.textContaining('https://example.test'), findsOneWidget);
    expect(find.text('Providers unavailable'), findsOneWidget);

    session.api.offline = false;
    session.api.model = 'second';
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsErrorState), findsNothing);
    expect(select().value, (provider: 'demo', model: 'second'));
    expect(session.api.writes, isEmpty);
  });

  testWidgets('Failed default model save does not offer a page retry', (tester) async {
    final session = _Session();
    await tester.pumpWidget(_app(session));
    await tester.pumpAndSettle();
    const choice = (provider: 'demo', model: 'second');
    tester.widget<ModelSelect>(find.byType(ModelSelect)).onChanged(choice);
    await tester.pumpAndSettle();
    expect(find.text('Default not saved'), findsOneWidget);
    expect(tester.widget<SettingsErrorState>(find.byType(SettingsErrorState)).retry, isNull);
    expect(find.text('Retry'), findsNothing);
    expect(session.api.writes, [choice]);
  });
}
