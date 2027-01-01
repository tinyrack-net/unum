import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'support/connections.dart';
import 'support/providers.dart';

const _check = 'POST /api/llm/connections/check';
const _patch = 'PATCH /api/settings/providers/p';

void main() {
  final l = lookupAppLocalizations(const Locale('en'));
  Finder field(String label) => find.byWidgetPredicate((w) => w is TRTextField && w.label == label);

  testWidgets('a blank name is validated on shortcut, corrected in place and submitted by Enter', (t) async {
    final server = await openProvider(t, presetProvider());
    final name = field(l.providerName);
    await type(t, name, ' ');
    final position = t.getTopLeft(input(name));
    expect(errorOf(t, name), isNull);
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.keyS);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pumpAndSettle();
    expect(errorOf(t, name), l.requestRequiredField(l.providerName));
    expect(t.getTopLeft(input(name)), position);
    expect(server.sent(_patch), isEmpty);
    expect(server.sent(_check), isEmpty);
    await type(t, name, 'Updated');
    expect(errorOf(t, name), isNull);
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(server.sent(_patch), [
      {'name': 'Updated'},
    ]);
  });

  testWidgets('manual authentication requires a referenced key and focuses it only on submit', (t) async {
    final server = await openProvider(
      t,
      providerJson(
        'p',
        name: 'Mine',
        extra: {
          'auth': 'none',
          'header_templates': {'x-custom': r'${API_KEY}'},
        },
      ),
    );
    expect(t.widget<TRTextField>(keyField).label, l.modelKey);
    await type(t, addressField, 'https://changed.test');
    expect(errorOf(t, keyField), isNull);
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(errorOf(t, keyField), l.providerKeyMissing);
    expect(t.widget<EditableText>(input(keyField)).focusNode.hasFocus, isTrue);
    expect(server.sent(_check), isEmpty);
    expect(server.sent(_patch), isEmpty);
    await type(t, keyField, 'sample');
    expect(errorOf(t, keyField), isNull);
  });

  testWidgets('a name is saved without checking the connection', (t) async {
    final server = await openProvider(t, presetProvider());
    expect(find.text('https://example.test'), findsOneWidget);
    expect(addressField, findsNothing);
    expect(keyField, findsNothing);
    await type(t, field(l.providerName), 'Renamed');
    await press(t, 'Save');
    expect(server.sent(_check), isEmpty);
    expect(server.sent(_patch), [
      {'name': 'Renamed'},
    ]);
  });

  testWidgets('a replaced key is checked first and a failure leaves the connection', (t) async {
    final server = await openProvider(t, presetProvider());
    server.checks.addAll([ConnectionServer.failure(400, 'key_rejected'), ConnectionServer.checked('d')]);
    await t.tap(find.byKey(const ValueKey('provider-replace-key')));
    await t.pumpAndSettle();
    expect(t.widget<EditableText>(input(keyField)).focusNode.hasFocus, isTrue);
    await type(t, keyField, 'new');
    await press(t, 'Save');
    expect(errorOf(t, keyField), l.providerKeyRejected);
    expect(server.sent(_patch), isEmpty);
    server.saves.addAll([
      (503, {'error': 'later'}),
      (200, server.data),
    ]);
    await press(t, 'Save');
    expect(server.sent(_check).last, {
      'replace': 'p',
      'connection': {'kind': 'preset', 'preset': 'groq', 'api_key': 'new'},
    });
    // The verified draft survives a failed save: no second check.
    expect(find.text('later'), findsOneWidget);
    await press(t, 'Retry');
    expect(server.sent(_check), hasLength(2));
    expect(server.sent(_patch), List.filled(2, {'draft_id': 'd'}));
    expect(find.byType(TRDialog), findsNothing);
  });

  testWidgets('Switch to Custom keeps the saved key only for the same endpoint', (t) async {
    final server = await openProvider(t, presetProvider());
    await press(t, l.providerSwitchCustom);
    expect(find.text(l.providerSwitchCustom), findsNothing);
    expect(textOf(t, addressField), 'https://example.test');
    await type(t, addressField, 'https://other.test');
    expect(find.text(l.providerCredentialsRequired), findsNothing);
    await press(t, 'Save');
    expect(find.text(l.providerCredentialsRequired), findsOneWidget);
    expect(server.sent(_patch), isEmpty);
    expect(server.sent(_check), isEmpty);
    await type(t, addressField, 'https://example.test');
    await press(t, 'Save');
    expect(server.sent(_check).single, {
      'replace': 'p',
      'keep_credentials': true,
      'connection': {
        'kind': 'custom',
        'base_url': 'https://example.test',
        'protocol': 'chat',
        'auth': 'bearer',
        'auth_header': '',
        'header_templates': <String, dynamic>{},
        'extra_body': <String, dynamic>{},
        'headers': <String, dynamic>{},
      },
    });
    expect(server.sent(_patch), [
      {'draft_id': 'draft-1'},
    ]);
  });

  testWidgets('Back leaves Custom for the preset form without losing the name', (t) async {
    await openProvider(t, presetProvider());
    await type(t, field(l.providerName), 'Kept');
    await press(t, l.providerSwitchCustom);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text(l.discardChanges), findsNothing);
    expect(find.text(l.providerSwitchCustom), findsOneWidget);
    expect(textOf(t, field(l.providerName)), 'Kept');
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text(l.discardChanges), findsOneWidget);
  });

  testWidgets('a local address needs its key again, or none at all', (t) async {
    final server = await openProvider(
      t,
      providerJson('p', name: 'Mine', kind: 'local', preset: 'ollama', key: 'vault'),
    );
    await type(t, addressField, 'http://10.0.0.2/v1');
    expect(find.text(l.providerCredentialsRequired), findsNothing);
    await press(t, 'Save');
    expect(find.text(l.providerCredentialsRequired), findsOneWidget);
    expect(server.sent(_patch), isEmpty);
    await press(t, l.providerRemoveCredentials);
    await press(t, 'Save');
    expect(server.sent(_check).single, {
      'replace': 'p',
      'connection': {'kind': 'preset', 'preset': 'ollama', 'base_url': 'http://10.0.0.2/v1'},
    });
  });

  testWidgets('an account signs in again with the same vendor and has no Custom', (t) async {
    captureLinks(t);
    final server = await openProvider(
      t,
      providerJson('p', name: 'Mine', kind: 'account', preset: 'claude', key: 'vault'),
    );
    server.checks.addAll([
      ConnectionServer.failure(400, 'sign_in_failed'),
      ConnectionServer.checked('d', models: [], listing: 'unreachable'),
    ]);
    expect(find.text(l.providerSwitchCustom), findsNothing);
    expect(find.textContaining('nofficial'), findsNothing);
    expect(callbackField, findsNothing);
    for (final code in ['bad', 'good']) {
      await press(t, l.mcpSignInAgain);
      expect(errorOf(t, callbackField), isNull);
      await press(t, 'Save');
      expect(server.sent(_check), hasLength(code == 'bad' ? 0 : 1));
      expect(errorOf(t, callbackField), l.providerSignInMissing);
      await type(t, callbackField, code);
      await press(t, 'Save');
      if (code == 'bad') expect(find.text(l.providerSignInFailed), findsOneWidget);
    }
    expect(server.sent(_check).last, {
      'replace': 'p',
      'connection': {'kind': 'account', 'vendor': 'claude', 'callback': 'good'},
    });
    expect(server.sent(_patch), [
      {'draft_id': 'd'},
    ]);
  });

  testWidgets('a custom connection keeps its request options and secret headers', (t) async {
    final server = await openProvider(
      t,
      providerJson(
        'p',
        name: 'Mine',
        key: 'vault',
        extra: {
          'auth': 'header',
          'auth_header': 'x-api-key',
          'header_templates': {'x-session': r'$SESSION_ID'},
          'extra_body': {'a': 1},
          'header_names': ['x-private'],
        },
      ),
    );
    await press(t, l.mcpHeader);
    expect(find.textContaining('x-private', findRichText: true), findsOneWidget);
    await type(t, find.byKey(const ValueKey('provider-auth-header')), 'x-new');
    expect(find.text(l.providerCredentialsRequired), findsNothing);
    await press(t, 'Save');
    expect(find.text(l.providerCredentialsRequired), findsOneWidget);
    expect(server.sent(_patch), isEmpty);
    await type(t, find.byKey(const ValueKey('provider-auth-header')), 'x-api-key');
    await press(t, l.providerBody);
    await type(t, find.byKey(const ValueKey('provider-extra-body')), '{"a":2}');
    await press(t, 'Save');
    final sent = server.sent(_check).single;
    expect(sent['keep_credentials'], isTrue);
    expect(sent['connection'], containsPair('extra_body', {'a': 2}));
    expect(sent['connection'], containsPair('header_templates', {'x-session': r'$SESSION_ID'}));
    expect(sent['connection'], isNot(contains('api_key')));
  });

  testWidgets('the default stays until another is chosen, unless it is the last one', (t) async {
    final removal = find.ancestor(
      of: find.text('Remove', findRichText: true),
      matching: find.byType(TRNavigationRow),
    );
    TRNavigationRow remove() => t.widget<TRNavigationRow>(removal);
    await openProvider(t, presetProvider(), model: ('p', 'alpha'), others: [providerJson('other')]);
    expect(find.ancestor(of: removal, matching: find.byType(TRSettingsGroup)), findsOneWidget);
    expect(remove().onPressed, isNull);
    expect(find.text(l.providerDefaultLocked), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    final server = await openProvider(t, presetProvider(), model: ('p', 'alpha'));
    final staleRemove = remove().onPressed!;
    await type(t, field(l.providerName), 'Modified');
    expect(remove().onPressed, isNull);
    staleRemove();
    await t.pumpAndSettle();
    expect(find.byType(TRAlertDialog), findsNothing);
    final save = t.widget<TRIconButton>(headerAction('Save')).onPressed!;
    await type(t, field(l.providerName), 'Mine');
    final action = remove().onPressed!;
    action();
    action();
    save();
    await t.pumpAndSettle();
    expect(find.byType(TRAlertDialog), findsOneWidget);
    final result = Completer<(int, Json)>();
    server.saves.add(result.future);
    await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Remove')));
    await t.pump();
    save();
    expect(server.sent('DELETE /api/settings/providers/p'), hasLength(1));
    expect(server.sent(_patch), isEmpty);
    result.complete((200, {...providersJson([]), 'presets': <Json>[]}));
    await t.pumpAndSettle();
    expect(find.text(l.setupChatHint), findsOneWidget);
  });
}
