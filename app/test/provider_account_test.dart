import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/settings_page.dart';

import 'support/connections.dart';
import 'support/providers.dart';

const _check = 'POST /api/llm/connections/check';
const _save = 'POST /api/settings/providers';

Future<ConnectionSession> _open(
  WidgetTester t,
  ConnectionServer server, {
  Size size = const Size(1100, 1400),
}) async {
  final session = ConnectionSession(server);
  addTearDown(session.queries.dispose);
  await show(t, ModelSettings(session: session), size: size);
  await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Add provider'));
  await t.pumpAndSettle();
  return session;
}

ConnectionServer _configured() => ConnectionServer(
  providers: [providerJson('first', name: 'First', kind: 'api_key', preset: 'openai', key: 'vault')],
  model: ('first', 'alpha'),
);

TRSelect<String> _models(WidgetTester t) => t.widget<TRSelect<String>>(modelSelect);

void main() {
  final l = lookupAppLocalizations(const Locale('en'));

  testWidgets('compact Add provider consumes Back above the model category', (t) async {
    await _open(t, _configured(), size: const Size(390, 844));
    final picker = find.byKey(const ValueKey('provider-search'));
    final context = t.element(picker);
    final route = ModalRoute.of(context)!;
    // Only pageless root routes are armed by overlayHistory on compact web.
    expect(route.settings, isNot(isA<Page>()));
    final root = Navigator.of(context, rootNavigator: true);
    expect(route.navigator, same(root));
    Future<void> back() async {
      await root.maybePop();
      await t.pumpAndSettle();
    }

    await choose(t, 'custom');
    await t.enterText(find.byType(EditableText).first, 'Draft');
    await t.pumpAndSettle();
    await back();
    await press(t, 'Cancel');
    expect(find.text('Draft'), findsOneWidget);
    await back();
    await press(t, 'Discard');
    expect(picker, findsOneWidget);
    expect(route.isCurrent, isTrue);
    await back();
    expect(headerAction('Add provider'), findsOneWidget);
  });

  testWidgets('the picker groups providers, filters by name and keeps Custom last', (t) async {
    await _open(t, _configured());
    final rows = find.byType(TRNavigationRow);
    final labels = [for (final row in t.widgetList<TRNavigationRow>(rows)) (row.label as Text).data];
    expect(labels.first, 'OpenAI Codex');
    expect(labels.last, 'Custom');
    expect(labels.where((n) => n == 'OpenAI'), hasLength(1));
    expect(find.text('Sign in with an account'), findsOneWidget);
    expect(find.textContaining('nofficial'), findsNothing);
    final search = find.byKey(const ValueKey('provider-search'));
    await type(t, search, 'OLL');
    expect(rows, findsOneWidget);
    await type(t, search, 'nothing');
    expect(rows, findsNothing);
    expect(find.text('No provider matches'), findsOneWidget);
    // Enter opens the only match without reaching for the pointer.
    await type(t, search, 'groq');
    await t.testTextInput.receiveAction(TextInputAction.search);
    await t.pumpAndSettle();
    expect(keyField, findsOneWidget);
  });

  testWidgets('a rejected key is reported on its field, then one submission saves at once', (t) async {
    final server = _configured();
    final pending = Completer<(int, Json)>();
    server.checks.addAll([ConnectionServer.failure(400, 'key_rejected'), pending.future]);
    final session = await _open(t, server);
    await choose(t, 'opencode-go');
    expect(find.text('https://opencode.ai/inference/go/openai/v1'), findsOneWidget);
    expect(addressField, findsNothing);
    expect(modelId, findsNothing);
    expect(errorOf(t, keyField), isNull);
    await press(t, 'Connect');
    expect(errorOf(t, keyField), l.providerKeyMissing);
    expect(server.sent(_check), isEmpty);

    await type(t, keyField, ' wrong ');
    expect(errorOf(t, keyField), isNull);
    await press(t, 'Connect');
    expect(errorOf(t, keyField), l.providerKeyRejected);
    expect(t.widget<EditableText>(input(keyField)).focusNode.hasFocus, isTrue);
    expect(session.rejected, isFalse);
    expect(modelId, findsNothing);

    await type(t, keyField, 'right');
    final submit = t.widget<TRIconButton>(headerAction('Connect')).onPressed!;
    submit();
    submit();
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pump();
    expect(server.sent(_check), [
      {
        'connection': {'kind': 'preset', 'preset': 'opencode-go', 'api_key': 'wrong'},
      },
      {
        'connection': {'kind': 'preset', 'preset': 'opencode-go', 'api_key': 'right'},
      },
    ]);
    pending.complete(ConnectionServer.checked('ready'));
    await t.pumpAndSettle();
    expect(server.sent(_save), [
      {'draft_id': 'ready'},
    ]);
    expect(find.byType(TRDialog), findsNothing);
    expect(find.text(l.providerAdded('Added')), findsOneWidget);
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
  });

  testWidgets('an unreachable local server keeps its input and offers Retry', (t) async {
    final server = _configured()..checks.add(ConnectionServer.failure(502, 'unreachable'));
    await _open(t, server);
    await choose(t, 'bifrost');
    expect(textOf(t, addressField), isEmpty);
    expect(errorOf(t, addressField), isNull);
    await press(t, 'Connect');
    expect(errorOf(t, addressField), l.setupNoUrl);
    expect(server.sent(_check), isEmpty);
    await type(t, addressField, 'http://127.0.0.1:8080/v1');
    await press(t, 'Connect');
    expect(find.text(l.providerUnreachable), findsOneWidget);
    expect(headerAction('Connect'), findsNothing);
    expect(textOf(t, addressField), 'http://127.0.0.1:8080/v1');
    expect(modelId, findsNothing);
    server.checks
      ..clear()
      ..add(ConnectionServer.checked('ready'));
    await press(t, 'Retry');
    expect(server.sent(_check).last, {
      'connection': {'kind': 'preset', 'preset': 'bifrost', 'base_url': 'http://127.0.0.1:8080/v1'},
    });
    expect(server.sent(_save), hasLength(1));
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
  });

  testWidgets('the first connection chooses a default from the list, or an ID typed last', (t) async {
    final server = ConnectionServer();
    await _open(t, server);
    await choose(t, 'groq');
    await type(t, keyField, 'key');
    await press(t, 'Connect');
    expect(find.text(l.providerConnected('Groq')), findsOneWidget);
    expect(server.sent(_save), isEmpty);
    expect(keyField, findsNothing);
    expect(_models(t).errorText, isNull);
    await press(t, 'Done');
    expect(server.sent(_save), isEmpty);
    expect(_models(t).errorText, l.modelMissing);
    final list = _models(t);
    expect(list.items.map((i) => i.label), ['alpha', 'beta', 'Enter a model not in the list']);
    expect(list.filter!(list.items.first, 'zzz'), isFalse);
    expect(list.filter!(list.items.last, 'zzz'), isTrue);
    await t.tap(modelSelect);
    await t.pumpAndSettle();
    await press(t, 'Enter a model not in the list');
    expect(modelSelect, findsNothing);
    await type(t, modelId, 'private/model');
    // Returning to the list must not submit the hidden value.
    await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == l.modelChooseList));
    await t.pumpAndSettle();
    expect(_models(t).value, isNull);
    _models(t).onValueChange!('beta');
    await t.pumpAndSettle();
    await press(t, 'Done');
    expect(server.sent(_save), [
      {'draft_id': 'draft-1', 'default_model': 'beta'},
    ]);
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
  });

  testWidgets('only an unsupported listing opens manual entry, and a rejected model keeps the draft', (
    t,
  ) async {
    final server = ConnectionServer()
      ..checks.add(ConnectionServer.checked('d', models: [], listing: 'unsupported'))
      ..saves.addAll([
        ConnectionServer.failure(400, 'invalid'),
        ConnectionServer.failure(410, 'draft_expired'),
      ]);
    await _open(t, server);
    await choose(t, 'groq');
    await type(t, keyField, 'key');
    await press(t, 'Connect');
    expect(find.text(l.providerNoList), findsOneWidget);
    await type(t, modelId, 'typed');
    await press(t, 'Done');
    expect(find.text('server: invalid'), findsOneWidget);
    expect(textOf(t, modelId), 'typed');
    await press(t, 'Done');
    expect(server.sent(_save), List.filled(2, {'draft_id': 'd', 'default_model': 'typed'}));
    // An expired draft needs a new check, and the key is no longer held.
    expect(find.text(l.providerDraftExpired), findsOneWidget);
    expect(textOf(t, keyField), isEmpty);
  });

  testWidgets('an account signs in once: a failed list is retried with the same draft', (t) async {
    final links = captureLinks(t);
    final server = ConnectionServer()
      ..checks.addAll([
        ConnectionServer.failure(400, 'sign_in_failed'),
        ConnectionServer.checked('d', models: [], listing: 'unreachable'),
        ConnectionServer.failure(502, 'unreachable'),
        ConnectionServer.checked('d'),
      ]);
    await _open(t, server);
    await choose(t, 'codex');
    expect(find.textContaining('nofficial'), findsNothing);
    expect(find.text(l.accountProviderCodexHint), findsOneWidget);
    expect(find.text(l.providerSwitchCustom), findsNothing);
    expect(errorOf(t, callbackField), isNull);
    await press(t, 'Connect');
    expect(errorOf(t, callbackField), l.providerSignInMissing);
    expect(server.sent(_check), isEmpty);
    await press(t, l.providerOpenSignIn);
    expect(links, ['https://auth.openai.com/oauth']);
    expect(t.widget<TRTextField>(callbackField).obscureText, isTrue);
    await type(t, callbackField, 'first#state');
    await press(t, 'Connect');
    expect(errorOf(t, callbackField), l.providerSignInFailed);
    expect(textOf(t, callbackField), isEmpty);

    await press(t, l.providerOpenSignIn);
    expect(server.sent('POST /api/llm/connections/account/codex/start'), hasLength(2));
    await type(t, callbackField, 'second#state');
    await press(t, 'Connect');
    expect(server.sent(_check).last['connection'], {
      'kind': 'account',
      'vendor': 'codex',
      'callback': 'second#state',
    });
    for (var i = 0; i < 2; i++) {
      expect(modelId, findsNothing);
      expect(modelSelect, findsNothing);
      expect(callbackField, findsNothing);
      await press(t, 'Retry');
      expect(server.sent(_check).last['connection'], {'kind': 'draft', 'draft_id': 'd'});
    }
    _models(t).onValueChange!('alpha');
    await t.pumpAndSettle();
    await press(t, 'Done');
    expect(server.sent(_save), [
      {'draft_id': 'd', 'default_model': 'alpha'},
    ]);
    expect(server.sent('POST /api/llm/connections/account/codex/start'), hasLength(2));
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
  });

  testWidgets('a refused re-check returns to sign-in instead of repeating a discarded draft', (t) async {
    final server = ConnectionServer()
      ..checks.addAll([
        ConnectionServer.checked('d', models: [], listing: 'unreachable'),
        ConnectionServer.failure(400, 'key_rejected'),
      ]);
    await _open(t, server);
    await choose(t, 'claude');
    await type(t, callbackField, 'code#state');
    await press(t, 'Connect');
    await press(t, 'Retry');
    expect(errorOf(t, callbackField), l.providerSignInFailed);
    expect(headerAction('Connect'), findsOneWidget);
    expect(headerAction('Retry'), findsNothing);
  });

  testWidgets('an account is saved without its list when a default model exists', (t) async {
    final server = _configured()
      ..checks.add(ConnectionServer.checked('d', models: [], listing: 'unreachable'));
    await _open(t, server);
    await choose(t, 'claude');
    await type(t, callbackField, 'code#state');
    await press(t, 'Connect');
    expect(server.sent(_save), [
      {'draft_id': 'd'},
    ]);
    expect(find.byType(TRDialog), findsNothing);
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
  });

  testWidgets('switching to Custom keeps the endpoint and key, and a new address drops the key', (t) async {
    final server = _configured();
    await _open(t, server);
    await choose(t, 'openai');
    await type(t, keyField, 'typed-key');
    await press(t, l.providerSwitchCustom);
    expect(textOf(t, addressField), 'https://api.openai.com/v1');
    expect(textOf(t, keyField), 'typed-key');
    await type(t, addressField, 'https://proxy.test/v1');
    expect(textOf(t, keyField), isEmpty);
    await type(t, keyField, 'proxy-key');
    await press(t, l.providerBody);
    await type(t, find.byKey(const ValueKey('provider-extra-body')), '[]');
    expect(find.text(l.providerBodyInvalid), findsNothing);
    await press(t, 'Connect');
    expect(find.text(l.providerBodyInvalid), findsOneWidget);
    expect(server.sent(_check), isEmpty);
    await type(t, find.byKey(const ValueKey('provider-extra-body')), '{"temperature":0.5}');
    await press(t, 'Connect');
    expect(server.sent(_check), [
      {
        'connection': {
          'kind': 'custom',
          'base_url': 'https://proxy.test/v1',
          'protocol': 'responses',
          'auth': 'bearer',
          'auth_header': '',
          'header_templates': <String, dynamic>{},
          'extra_body': {'temperature': 0.5},
          'api_key': 'proxy-key',
          'headers': <String, dynamic>{},
        },
      },
    ]);
    expect(server.sent(_save), [
      {'draft_id': 'draft-1', 'name': 'OpenAI'},
    ]);
    await t.pump(const Duration(seconds: 10));
    await t.pumpAndSettle();
  });

  for (final size in const [Size(1100, 1400), Size(320, 640)]) {
    testWidgets('Back confirms unsaved input and ignores a late answer at ${size.width}', (t) async {
      final server = _configured();
      final late = Completer<(int, Json)>();
      server.checks.add(late.future);
      await _open(t, server, size: size);
      await choose(t, 'groq');
      // Nothing typed: straight back to the picker.
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byKey(const ValueKey('provider-search')), findsOneWidget);
      await choose(t, 'groq');
      await type(t, keyField, 'secret');
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text(l.discardChanges), findsOneWidget);
      await press(t, 'Cancel');
      expect(textOf(t, keyField), 'secret');

      await press(t, 'Connect', settle: false);
      // Leaving during a check cancels it and keeps the input.
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.text(l.discardChanges), findsNothing);
      expect(textOf(t, keyField), 'secret');
      late.complete(ConnectionServer.checked('late'));
      await t.pumpAndSettle();
      expect(server.sent(_save), isEmpty);
      expect(keyField, findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await press(t, 'Discard');
      expect(find.byKey(const ValueKey('provider-search')), findsOneWidget);
      await choose(t, 'groq');
      expect(textOf(t, keyField), isEmpty);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('every step is labelled and fits a narrow screen with large text', (t) async {
    final semantics = t.ensureSemantics();
    t.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await _open(t, ConnectionServer(), size: const Size(320, 700));
    for (final preset in ['groq', 'ollama', 'claude', 'custom']) {
      await choose(t, preset);
      expect(t.takeException(), isNull, reason: preset);
      await expectLater(t, meetsGuideline(labeledTapTargetGuideline));
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
    }
    semantics.dispose();
  });

  test('coded failures never sign the user out or look like an outage', () {
    for (final (status, code) in [(400, 'key_rejected'), (401, 'key_rejected'), (502, 'unreachable')]) {
      final error = ApiException(status, '', code: code);
      expect(error.unauthorized, isFalse);
      expect(error.connectionFailure, isFalse);
    }
    expect(const ApiException(401, '').unauthorized, isTrue);
    expect(const ApiException(502, '').connectionFailure, isTrue);
  });

  test('account sign-in rejects unexpected origins', () async {
    final server = ConnectionServer();
    final api = ConnectionSession(server).api;
    expect((await api.startAccount('codex')).host, 'auth.openai.com');
    expect((await api.startAccount('claude')).host, 'claude.ai');
    // The fixture answers with the Claude page for any other vendor.
    await expectLater(api.startAccount('other').then((u) => u.host), completion('claude.ai'));
  });
}
