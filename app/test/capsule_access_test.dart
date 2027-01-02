import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

class _Api implements CoreApi {
  final writes = <CapsuleAccess>[];
  final result = Completer<CapsuleAccess>();
  @override
  Future<CapsuleAccess> saveCapsuleAccess(String id, CapsuleAccess access) {
    expect(id, 'counter');
    writes.add(access);
    return result.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => fail('Unexpected ${invocation.memberName}');
}

class _Session extends AppSession {
  _Session() : super.demo();
  @override
  final _Api api = _Api();
}

Future<_Api> _open(WidgetTester t, {bool accountsOnly = false}) async {
  final session = _Session();
  addTearDown(session.dispose);
  final access = CapsuleAccess.fromJson({
    'source_revision': 2,
    'revision': 123,
    'tools': {'first': 'allow', 'second': 'ask'},
    'network': {'https://a.example': 'inherit', 'https://b.example': 'ask'},
    'credentials': accountsOnly
        ? {
            'report': {
              'title': 'Reports',
              'kind': 'api_token',
              'origins': ['https://a.example'],
              'id': 'unavailable',
            },
          }
        : <String, dynamic>{},
    'profiles': <String, dynamic>{},
    'environments': <String, dynamic>{},
  });
  await t.pumpWidget(
    MaterialApp(localizationsDelegates: appDelegates, theme: TinyrackTheme.light(), home: const Scaffold()),
  );
  unawaited(
    showCapsuleAccessEditor(
      t.element(find.byType(Scaffold)),
      session,
      const CapsuleSummary('counter', 'Counter', 2),
      access,
      [],
      [],
      [],
      accountsOnly: accountsOnly,
    ),
  );
  await t.pumpAndSettle();
  return session.api;
}

Editing _editor(WidgetTester t) => t.widget<SettingsPage>(find.byType(SettingsPage)).pattern as Editing;

void main() {
  testWidgets('bulk decision stages only its group; save holds the lane through completion', (t) async {
    final api = await _open(t);
    expect(_editor(t).onSave, isNull);
    await t.tap(find.byKey(const ValueKey('all:Tools')));
    await t.pumpAndSettle();
    await t.tap(find.text(lookupAppLocalizations(const Locale('en')).permDeny));
    await t.pumpAndSettle();
    expect(api.writes, isEmpty);
    final save = _editor(t).onSave!;
    save();
    save();
    await t.pump();
    expect(_editor(t).busy, isTrue);
    expect(_editor(t).onSave, isNull);
    await t.binding.handlePopRoute();
    await t.pump();
    final access = api.writes.single;
    expect(access.tools, {'first': CapsuleDecision.deny, 'second': CapsuleDecision.deny});
    expect(access.network, {
      'https://a.example': CapsuleDecision.inherit,
      'https://b.example': CapsuleDecision.ask,
    });
    expect((access.sourceRevision, access.accessToken), (2, 123));
    api.result.complete(access);
    await t.pumpAndSettle();
    expect(find.byType(SettingsPage), findsNothing);
  });
  testWidgets('inherit round-trips and bulk reset only clears the selected group', (t) async {
    final api = await _open(t);
    final l = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l.capsuleAccessInheritHint), findsOneWidget);
    expect(find.text(l.capsuleAccessInheritGlobal), findsOneWidget);
    expect(find.text(l.capsuleAccessRuleSummary(1, 1)), findsOneWidget);
    expect(_editor(t).dirty, isFalse);
    await t.tap(find.byKey(ValueKey('all:${l.sourceNetwork}')));
    await t.pumpAndSettle();
    await t.tap(find.text(l.capsuleAccessInheritGlobal).hitTestable());
    await t.pumpAndSettle();
    expect(api.writes, isEmpty);
    expect(find.text(l.capsuleAccessRuleSummary(2, 0)), findsOneWidget);
    expect(find.text(l.capsuleAccessRuleSummary(0, 2)), findsOneWidget);
    _editor(t).onSave!();
    await t.pump();
    final access = api.writes.single;
    expect(access.toJson()['network'], {'https://a.example': 'inherit', 'https://b.example': 'inherit'});
    expect(access.toJson()['tools'], {'first': 'allow', 'second': 'ask'});
    api.result.complete(access);
    await t.pumpAndSettle();
  });
  testWidgets('accounts only: unbinding protects exit, conflict cannot replay', (t) async {
    final api = await _open(t, accountsOnly: true);
    expect(find.byType(TRSelect<CapsuleDecision>), findsNothing);
    expect(find.text(lookupAppLocalizations(const Locale('en')).capsuleAccessInheritHint), findsNothing);
    t.widget<TRSelect<String>>(find.byType(TRSelect<String>)).onValueChange!('');
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('Discard'), findsWidgets);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    final save = _editor(t).onSave!;
    save();
    api.result.completeError(const ApiException(409, 'conflict'));
    await t.pumpAndSettle();
    expect(_editor(t).dirty, isTrue);
    expect(_editor(t).onSave, isNull);
    save();
    expect(api.writes.single.credentials['report']!.id, isNull);
    expect(api.writes.single.toJson()['network'], {
      'https://a.example': 'inherit',
      'https://b.example': 'ask',
    });
  });
}
