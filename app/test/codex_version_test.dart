import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'support/connections.dart';
import 'support/providers.dart';

const _patch = 'PATCH /api/settings/providers/p';
const _models = 'GET /api/settings/providers/p/models';
Json _account({String preset = 'codex', String? version, bool supported = true}) => providerJson(
  'p',
  name: 'Mine',
  kind: 'account',
  preset: preset,
  key: 'vault',
  extra: {if (supported) 'codex_default_version': '0.181.0', 'codex_version': ?version},
);

void main() {
  final l = lookupAppLocalizations(const Locale('en'));
  final field = find.byKey(const ValueKey('provider-codex-version'));

  testWidgets('version-only edit refreshes the mounted model picker without signing in', (t) async {
    final account = _account();
    final server = await openProvider(t, account);
    expect(t.widget<TRTextField>(field).placeholder, '0.181.0');
    final name = find.byWidgetPredicate((w) => w is TRTextField && w.label == l.providerName);
    expect(t.getSize(field).height, t.getSize(name).height);
    await type(t, field, '0.182.0');
    server.calls.clear();
    account['codex_version'] = '0.182.0';
    server.models = ['new-model'];
    await press(t, l.commonSave);
    expect(server.sent(_patch), [
      {'codex_version': '0.182.0'},
    ]);
    expect(server.calls.where((c) => c.$1.startsWith('POST')), isEmpty);
    expect(server.sent(_models), hasLength(1));
    final select = t.widget<TRSelect<ModelChoice>>(find.byType(TRSelect<ModelChoice>));
    final models = select.items.map((item) => item.value.model);
    expect(models, contains('new-model'));
    expect(models, isNot(contains('alpha')));
  });

  testWidgets('reset sends an empty override, failed save keeps the edit and catalog', (t) async {
    final server = await openProvider(t, _account(version: '0.177.0'));
    expect(textOf(t, field), '0.177.0');
    await type(t, field, '');
    expect(textOf(t, field), isEmpty);
    server.calls.clear();
    server.saves.add(ConnectionServer.failure(400, 'invalid'));
    await press(t, l.commonSave);
    expect(server.sent(_patch).single, {'codex_version': ''});
    expect(server.sent(_models), isEmpty);
    expect(textOf(t, field), isEmpty);
    server.saves.clear();
    await press(t, l.commonSave);
    expect(server.sent(_models), hasLength(1));
  });

  testWidgets('invalid versions block both button and keyboard submission', (t) async {
    final server = await openProvider(t, _account());
    for (final bad in ['1.2', '1.2.3.4', '00.1.2', '1.02.3', '1.2.03', '1.2.100000', 'v1.2.3', '1.2.-3']) {
      await type(t, field, bad);
      if (bad == '1.2') {
        expect(errorOf(t, field), isNull);
        await press(t, l.commonSave);
      }
      expect(errorOf(t, field), l.providerCodexVersionInvalid, reason: bad);
    }
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    expect(server.sent(_patch), isEmpty);
    expect(t.widget<TRIconButton>(headerAction(l.commonSave)).onPressed, isNotNull);
    await type(t, field, '99999.0.10000');
    expect(errorOf(t, field), isNull);
    await press(t, l.commonSave);
    expect(server.sent(_patch).single, {'codex_version': '99999.0.10000'});
  });

  testWidgets('unchanged override is omitted on rename', (t) async {
    final server = await openProvider(t, _account(version: '1.2.3'));
    await type(t, find.byWidgetPredicate((w) => w is TRTextField && w.label == l.providerName), 'Renamed');
    await press(t, l.commonSave);
    expect(server.sent(_patch).single, {'name': 'Renamed'});
  });

  for (final preset in ['codex', 'claude']) {
    testWidgets('hide the field for unsupported $preset connections', (t) async {
      await openProvider(t, _account(preset: preset, supported: preset != 'codex'));
      expect(field, findsNothing);
    });
  }
}
