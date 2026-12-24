import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/provider_dialog.dart';
import 'package:unum_app/src/pages/llm_fields.dart';
import 'package:unum_app/src/session.dart';

class _Session extends Fake implements AppSession {
  @override
  final _Api api = _Api();
}

class _Api extends Fake implements CoreApi {
  PutLlmProvider? input;
  final calls = <String>[];
  var response = Completer<LlmProviders>();

  @override
  Future<LlmProviders> saveProvider(PutLlmProvider provider, {String? id}) {
    input = provider;
    calls.add('save:$id');
    return response.future;
  }

  @override
  Future<LlmProviders> deleteProvider(String id) {
    calls.add('delete:$id');
    return response.future;
  }
}

void main() {
  const preset = {
    'id': 'custom',
    'name': 'Example',
    'base_url': 'https://example.test',
    'protocol': 'messages',
    'auth': 'header',
    'auth_header': 'x-api-key',
    'header_templates': {'x-session': r'$SESSION_ID'},
  };
  test('setup carries preset options and distinguishes clear from omit', () {
    final c = LlmFieldsController(baseUrl: '', model: '', serverHasKey: false);
    addTearDown(c.dispose);
    c.select(
      LlmPreset.fromJson(preset),
      LlmDefaults.fromJson({'base_url': '', 'model': '', 'has_key': false, 'presets': []}),
    );
    final json = c.provider.toJson();
    for (final key in ['protocol', 'auth', 'auth_header', 'header_templates']) {
      expect(json[key], preset[key]);
    }
    c.options.templates.removeLast().dispose();
    c.options.auth = 'none';
    c.options.protocol = 'gemini';
    expect(c.provider.toJson()['header_templates'], isEmpty);
    expect(c.provider.authHeader, '');
    expect(c.provider.protocol, 'gemini');
    for (final text in ['[1]', 'null', '{"a":']) {
      c.options.body.text = text;
      expect(() => c.provider, throwsA(isA<ApiException>()));
    }
    c.options.body.clear();
    expect(c.provider.extraBody, isEmpty);
  });

  testWidgets('saved credentials are bound to authentication but not public request options', (t) async {
    final session = _Session();
    final provider = LlmProviderView.fromJson({
      ...preset,
      'preset': 'custom',
      'model': 'demo',
      'key_source': 'vault',
      'header_names': ['x-private'],
      'extra_body': {
        'nested': {'flag': true},
      },
    });
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: const Scaffold(body: Text('home')),
      ),
    );
    final context = t.element(find.text('home'));
    final l = context.l10n;
    showTREditor<LlmProviders>(
      context: context,
      builder: (_) => ProviderDialog(session: session, presets: const [], provider: provider),
    );
    await t.pumpAndSettle();
    Future<void> save() async {
      await t.tap(find.text(l.settingsSaveChanges));
      await t.pump();
    }

    final header = find.byKey(const ValueKey('provider-auth-header'));
    await t.enterText(header, 'x-new');
    await save();
    expect(session.api.calls, isEmpty);
    expect(find.text(l.providerCredentialsRequired), findsOneWidget);
    await t.enterText(header, 'x-api-key');
    await t.pumpAndSettle();
    final warning = find.textContaining('x-private', findRichText: true);
    expect(warning, findsOneWidget);
    expect(find.ancestor(of: warning, matching: find.byType(TRSettingsForm)), findsNothing);
    for (final label in [l.providerPublic, l.providerBody]) {
      final row = find.text(label, findRichText: true).first;
      await Scrollable.ensureVisible(t.element(row), alignment: 0.5);
      await t.pumpAndSettle();
      await t.tap(row);
      await t.pumpAndSettle();
    }
    final body = t.widget<TRTextField>(find.byKey(const ValueKey('provider-extra-body')));
    expect(jsonDecode(body.controller!.text), provider.extraBody);
    final template = t
        .widgetList<EditableText>(find.byType(EditableText))
        .singleWhere((e) => e.controller.text == r'$SESSION_ID')
        .controller;
    await t.enterText(find.byKey(const ValueKey('provider-extra-body')), '[]');
    await save();
    expect(session.api.calls, isEmpty);
    expect(find.text(l.providerBodyInvalid), findsOneWidget);
    await t.enterText(find.byKey(const ValueKey('provider-extra-body')), '{"count":2}');
    await t.enterText(
      find.byWidgetPredicate((w) => w is EditableText && w.controller == template),
      r'$REQUEST_ID',
    );
    await save();
    final json = session.api.input!.toJson();
    expect(json['keep_credentials'], true);
    expect(json['header_templates'], {'x-session': r'$REQUEST_ID'});
    expect(json['extra_body'], {'count': 2});
    expect(json['headers'], isEmpty);
    expect(json, isNot(contains('api_key')));
    session.api.response.complete(LlmProviders.fromJson({'presets': [], 'providers': []}));
    await t.pumpAndSettle();
  });

  testWidgets('provider save and removal exclude each other through confirmation and recover on failure', (
    t,
  ) async {
    final session = _Session();
    final api = session.api;
    final provider = LlmProviderView.fromJson({
      'id': 'p',
      'name': 'Example',
      'preset': 'custom',
      'base_url': 'https://example.test',
      'model': 'test',
      'key_source': 'none',
      'header_names': [],
    });
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: const Scaffold(body: Text('home')),
      ),
    );
    final context = t.element(find.text('home'));
    final l = context.l10n;
    final result = showTREditor<LlmProviders>(
      context: context,
      builder: (_) =>
          ProviderDialog(session: session, presets: const [], provider: provider, canRemove: true),
    );
    await t.pumpAndSettle();
    VoidCallback action(String label) =>
        t.widget<TRButton>(find.ancestor(of: find.text(label), matching: find.byType(TRButton))).onPressed!;
    final prompt = find.byType(TRAlertDialog, skipOffstage: false);
    Future<void> choose(String label) async {
      await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text(label)));
      await t.pumpAndSettle();
    }

    // Retain the callbacks that can fire before disabled buttons rebuild.
    final remove = action(l.commonRemove);
    final save = action(l.settingsSaveChanges);
    remove();
    remove();
    save();
    await t.pumpAndSettle();
    expect(prompt, findsOneWidget);
    expect(api.calls, isEmpty);
    await choose(l.commonCancel);
    expect(prompt, findsNothing);

    action(l.settingsSaveChanges)();
    save();
    remove();
    await t.pump();
    expect(prompt, findsNothing);
    expect(api.calls, ['save:p']);
    api.response.completeError(const ApiException(400, 'Save failed'));
    await t.pumpAndSettle();
    expect(find.text('Save failed'), findsOneWidget);

    api.response = Completer<LlmProviders>();
    action(l.commonRemove)();
    await t.pumpAndSettle();
    await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text(l.commonRemove)));
    await t.pump();
    remove();
    save();
    expect(api.calls, ['save:p', 'delete:p']);
    await t.pump(const Duration(milliseconds: 450));
    await t.pump();
    expect(t.widget<TRButton>(find.widgetWithText(TRButton, l.settingsSaveChanges)).loading, isFalse);
    expect(t.widget<TRButton>(find.widgetWithText(TRButton, l.commonRemove)).loading, isTrue);
    api.response.completeError(const ApiException(400, 'Delete failed'));
    await t.pumpAndSettle();
    expect(prompt, findsNothing);
    expect(find.text('Delete failed'), findsOneWidget);

    api.response = Completer<LlmProviders>();
    action(l.commonRemove)();
    await t.pumpAndSettle();
    final deleted = LlmProviders.fromJson({'presets': [], 'providers': []});
    api.response.complete(deleted);
    await choose(l.commonRemove);
    expect(api.calls, ['save:p', 'delete:p', 'delete:p']);
    expect(await result, same(deleted));
  });
}
