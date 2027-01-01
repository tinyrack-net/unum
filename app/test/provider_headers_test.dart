import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/provider_form.dart';
import 'package:unum_app/src/pages/provider_headers.dart';
import 'package:unum_app/src/pages/settings_page.dart';

import 'support/connections.dart';
import 'support/providers.dart';

void main() {
  final l = lookupAppLocalizations(const Locale('en'));
  final advanced = find.byKey(const ValueKey('provider-advanced'), skipOffstage: false);
  final value = find.byType(TRTemplateField);
  const route = 'POST /api/llm/connections/check';
  Finder field(String label) => find.byWidgetPredicate((w) => w is TRTextField && w.label == label);

  testWidgets('add preset stays minimal until switching to Custom', (t) async {
    final session = ConnectionSession(ConnectionServer());
    addTearDown(session.queries.dispose);
    await show(t, ModelSettings(session: session));
    await press(t, l.providerAdd);
    await choose(t, 'openai');
    expect(advanced, findsNothing);
    expect(find.byType(TRTemplateField, skipOffstage: false), findsNothing);
    expect(keyField, findsOneWidget);
    await press(t, l.providerSwitchCustom);
    expect(advanced, findsOneWidget);
    await press(t, l.mcpHeader);
    await press(t, l.providerAddHeader);
    expect(value, findsOneWidget);
    expect(t.widget<TRTemplateField>(value).errorText, isNull);
    expect(errorOf(t, field(l.providerHeaderName)), isNull);
  });

  testWidgets('edit preset reveals one unified header section only in Custom', (t) async {
    await openProvider(t, presetProvider());
    expect(advanced, findsNothing);
    expect(find.byType(TRTemplateField, skipOffstage: false), findsNothing);
    await press(t, l.providerSwitchCustom);
    expect(advanced, findsOneWidget);
    expect(find.text(l.mcpHeader), findsOneWidget);
    await press(t, l.mcpHeader);
    expect(find.text(l.providerAddHeader, findRichText: true), findsOneWidget);
  });

  testWidgets('inserting the saved API key sends a reference, not a new credential', (t) async {
    final server = await openProvider(
      t,
      providerJson('p', name: 'Mine', key: 'vault', extra: {'auth': 'none'}),
    );
    await press(t, l.mcpHeader);
    await press(t, l.providerAddHeader);
    await type(t, field(l.providerHeaderName), 'Authorization');
    await type(t, value, 'Bearer ');
    final before = t.getSize(value);
    await press(t, l.commonSave);
    expect(server.sent(route), isEmpty);
    expect(t.widget<TRTemplateField>(value).errorText, l.providerHeaderSecretRequired);
    expect(t.getSize(value), before);
    await press(t, l.providerInsert);
    await press(t, l.modelKey);
    expect(t.widget<TRTemplateField>(value).controller.text, r'Bearer ${API_KEY}');
    expect(t.widget<TRTemplateField>(value).errorText, isNull);
    await press(t, l.commonSave);
    final request = server.sent(route).single;
    expect(request['keep_credentials'], true);
    expect(request['connection'], containsPair('header_templates', {'authorization': r'Bearer ${API_KEY}'}));
    expect(request['connection'], isNot(contains('api_key')));
  });

  testWidgets('new secret is isolated from the public template', (t) async {
    final server = await openProvider(t, providerJson('p', name: 'Mine', extra: {'auth': 'none'}));
    await press(t, l.mcpHeader);
    await press(t, l.providerAddHeader);
    await type(t, field(l.providerHeaderName), 'X-Api-Key');
    await press(t, l.providerInsert);
    await press(t, l.providerNewSecret);
    final secure = field(l.providerHiddenValue);
    expect(t.widget<TRTextField>(secure).obscureText, isTrue);
    await type(t, secure, 'sample');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(t.widget<TRTemplateField>(value).controller.text, r'${SECRET_1}');
    await press(t, l.commonSave);
    final request = server.sent(route).single['connection'] as Map;
    expect(request['header_templates'], {'x-api-key': r'${SECRET_1}'});
    expect(request['headers'], {'um-secret-1': 'sample'});
  });

  test('reference parser honors escaping and never expands unknown slots', () {
    expect(headerVariables(r'$$API_KEY $$${MODEL_ID} $REQUEST_ID'), ['MODEL_ID', 'REQUEST_ID']);
    final form = ConnectionForm.saved(
      provider(
        'p',
        extra: {
          'auth': 'none',
          'header_names': ['um-secret-3', 'x-private'],
          'header_templates': {'x-tag': r'prefix-${SECRET_3}-$MODEL_ID'},
        },
      ),
    );
    addTearDown(form.dispose);
    expect(form.validate(l), isNull);
    final h = form.options.templates.single;
    h.value.text = r'$SECRET_99';
    expect(form.validate(l)?.field, ConnectionField.options);
    h.value.text = r'${SECRET_3}';
    h.name.text = 'X-Private';
    expect(form.validate(l)?.field, ConnectionField.options);
    form.options.removedHeaders.add('x-private');
    expect((form.connection(l) as CustomConnection).headers, {'x-private': ''});
    form.url.text = 'https://another.example.test';
    expect(form.keepCredentials, isFalse);
    expect(form.validate(l), isNotNull);
  });

  test('header edits discard unreferenced new values and reject duplicate names', () {
    final form = ConnectionForm.saved(provider('p', extra: {'auth': 'none'}));
    addTearDown(form.dispose);
    final draft = form.options.draft(form.headers, []);
    draft.secrets.add(
      ProviderHeader()
        ..name.text = 'um-secret-1'
        ..value.text = 'sample',
    );
    draft.templates.add(
      ProviderHeader()
        ..name.text = 'x-a'
        ..value.text = r'$SECRET_1',
    );
    draft.templates.add(
      ProviderHeader()
        ..name.text = 'X-A'
        ..value.text = 'text',
    );
    expect(draft.errors(l).values, [l.providerHeaderWrongName]);
    draft.templates.first.value.clear();
    draft.prune();
    expect(form.headers, isEmpty);
    expect(draft.changes, isEmpty);
  });
}
