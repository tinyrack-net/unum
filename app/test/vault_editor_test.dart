import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/vault_editor.dart';
import 'package:unum_app/src/session.dart';

import 'capture_fonts.dart';

class _Session extends AppSession {
  _Session() : super.demo();
  @override
  final _Api api = _Api();
  SecretInfo? result;
}

SecretInfo _info({
  String name = 'Work',
  String kind = 'api_token',
  String origin = 'https://example.test:8443',
  List<String> fields = const ['token'],
}) => SecretInfo.fromJson({
  'id': 'work',
  'name': name,
  'origins': [origin],
  'kind': kind,
  'fields': fields,
  'updated_at': 0,
});

// Only usage metadata may be fetched; never read credential values.
class _Api extends Fake implements CoreApi {
  int writes = 0;
  bool fail = false;
  Map<String, String>? values;
  SecretInfo? updated;
  @override
  Future<List<SecretUsage>> secretUsage(String id) async => const [];
  @override
  Future<SecretInfo> createSecret({
    required String kind,
    required String name,
    required List<String> origins,
    required Map<String, String> fields,
  }) async {
    writes++;
    if (fail) throw Exception('private transport details');
    values = fields;
    return _info(name: name, kind: kind, origin: origins.single, fields: fields.keys.toList());
  }

  @override
  Future<SecretInfo> updateSecret(
    SecretInfo secret, {
    required String name,
    List<String>? origins,
    Map<String, String>? fields,
  }) async {
    updated = secret;
    writes++;
    values = fields;
    return _info(
      name: name,
      kind: secret.kind,
      origin: secret.origins.single,
      fields: fields?.keys.toList() ?? secret.fields,
    );
  }
}

Future<_Session> _open(WidgetTester t, {SecretInfo? existing, CapsuleCredential? credential}) async {
  final s = _Session();
  addTearDown(s.dispose);
  await t.pumpWidget(
    MaterialApp(localizationsDelegates: appDelegates, theme: TinyrackTheme.light(), home: const Scaffold()),
  );
  showVaultEditor(
    t.element(find.byType(Scaffold)),
    s,
    existing: existing,
    credential: credential,
  ).then((result) => s.result = result);
  await t.pumpAndSettle();
  return s;
}

Finder get _inputs => find.byType(EditableText);
Future<void> _enter(WidgetTester t, int index, String text) async {
  await t.enterText(_inputs.at(index), text);
  await t.pumpAndSettle();
}

Future<void> _tap(WidgetTester t, Finder target) async {
  await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

Future<void> _save(WidgetTester t) => _tap(t, find.byIcon(LucideIcons.save));

void _expectInvalid(WidgetTester t, int index, String message) {
  final save = find.ancestor(of: find.byIcon(LucideIcons.save), matching: find.byType(TRButton));
  expect(t.widget<TRButton>(save).onPressed, isNull);
  expect(t.widget<TRTextField>(find.byType(TRTextField).at(index)).errorText, message);
}

void main() {
  setUpAll(loadCaptureFonts);
  testWidgets('connected accounts can only be renamed', (t) async {
    final s = await _open(t, existing: _info(kind: 'o_auth'));
    expect(find.byType(TRSwitch), findsNothing);
    expect(_inputs, findsOneWidget);
    await _enter(t, 0, '  ');
    _expectInvalid(t, 0, t.element(_inputs.first).l10n.vaultEditorIncomplete);
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(s.api.writes, 0);
    await _enter(t, 0, 'Other');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(s.api.values, isNull);
    expect(s.result?.name, 'Other');
  });
  testWidgets('login validates exact scope and preserves password whitespace', (t) async {
    final s = await _open(t);
    await _enter(t, 0, ' Work ');
    await _enter(t, 2, 'alice');
    await _enter(t, 3, ' sample ');
    expect(t.widget<EditableText>(_inputs.last).obscureText, isTrue);
    for (final origin in [
      'http://a.test',
      'https://user@a.test',
      'https://a.test/path',
      'https://a.test:65536',
      'tls://a.test',
      'tls://a.test:0',
      'tls://127.0.0.1:443',
      'tls://a.test:993/',
    ]) {
      await _enter(t, 1, origin);
      _expectInvalid(t, 1, t.element(_inputs.first).l10n.vaultEditorInvalidOrigin);
      expect(s.api.writes, 0, reason: origin);
    }
    await _enter(t, 1, 'tls://mail.example.test:993');
    await _save(t);
    expect(s.result?.origins.single, 'tls://mail.example.test:993');
    expect(s.result?.name, 'Work');
    expect(s.result?.kind, 'login');
    expect(s.api.values, {'username': 'alice', 'password': ' sample '});
  });
  testWidgets('custom token fields reject duplicates and never reuse login values', (t) async {
    final s = await _open(t);
    await _enter(t, 0, 'Service');
    await _enter(t, 1, 'https://example.test:8443');
    await _enter(t, 3, 'discarded');
    t.widget<TRSelect<String>>(find.byType(TRSelect<String>)).onValueChange!('api_token');
    await t.pumpAndSettle();
    expect(t.widget<EditableText>(_inputs.last).controller.text, isEmpty);
    await _enter(t, 2, 'client_id');
    await _enter(t, 3, 'sample');
    await _tap(t, find.text('Add field'));
    await _enter(t, 4, ' client_id ');
    await _enter(t, 5, 'second');
    final l = t.element(_inputs.first).l10n;
    _expectInvalid(t, 4, l.vaultEditorFieldError);
    await _enter(t, 4, ' ToTp ');
    _expectInvalid(t, 4, l.vaultEditorFieldError);
    await _enter(t, 4, ' ');
    _expectInvalid(t, 4, l.vaultEditorIncomplete);
    expect(s.api.writes, 0);
    await _enter(t, 4, 'client_secret');
    await _save(t);
    expect(s.result?.kind, 'api_token');
    expect(s.result?.origins.single, 'https://example.test:8443');
    expect(s.api.values, {'client_id': 'sample', 'client_secret': 'second'});
  });
  testWidgets('rename alone sends no fields, including after abandoning replacement', (t) async {
    final existing = _info();
    final s = await _open(t, existing: existing);
    expect(_inputs, findsNWidgets(2));
    await _tap(t, find.byType(TRSwitch));
    await _enter(t, 3, 'discarded');
    await _tap(t, find.byType(TRSwitch));
    await _enter(t, 0, 'Renamed');
    await _save(t);
    expect(s.api.updated, same(existing));
    expect(s.result?.name, 'Renamed');
    expect(s.api.values, isNull);
  });
  testWidgets('replacement starts blank and requires all new values', (t) async {
    final existing = _info(fields: ['id', 'key']);
    final s = await _open(t, existing: existing);
    await _tap(t, find.byType(TRSwitch));
    expect(t.widgetList<EditableText>(_inputs).map((e) => e.controller.text), [
      'Work',
      'https://example.test:8443',
      'id',
      '',
      'key',
      '',
    ]);
    await _enter(t, 3, 'one');
    _expectInvalid(t, 5, t.element(_inputs.first).l10n.vaultEditorIncomplete);
    await t.showKeyboard(_inputs.last);
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(s.api.writes, 0);
    await _enter(t, 5, 'two');
    await _save(t);
    expect(s.api.updated, same(existing));
    expect(s.api.values, {'id': 'one', 'key': 'two'});
  });
  testWidgets('capsule creation fixes scope, clears rejected input, never binds', (t) async {
    final credential = CapsuleCredential.fromJson({
      'title': 'Mail',
      'origins': ['tls://mail.example.test:993'],
      'kind': 'api_token',
    });
    final s = await _open(t, credential: credential);
    expect(find.byType(TRSelect<String>), findsNothing);
    expect(_inputs, findsNWidgets(3));
    s.api.fail = true;
    await _enter(t, 2, 'sample');
    await _save(t);
    expect(find.textContaining('private transport'), findsNothing);
    expect(t.widget<EditableText>(_inputs.last).controller.text, isEmpty);
    s.api.fail = false;
    await _enter(t, 2, 'new');
    await _save(t);
    expect(credential.matches(s.result!), isTrue);
    expect(s.api.values, {'token': 'new'});
    expect(credential.id, isNull);
  });
}
