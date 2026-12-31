import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/loading.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/queries.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

class _Api extends Fake implements CoreApi {
  final signedIn = Completer<List<SessionInfo>>();
  final online = Completer<List<OnlineDevice>>();

  @override
  Future<AccountInfo> me() async => AccountInfo.fromJson({
    'id': 'me',
    'email': 'me@example.test',
    'display_name': 'Me',
    'role': 'user',
    'status': 'active',
  });
  @override
  Future<List<SessionInfo>> sessions() async => [
    for (final item in await signedIn.future)
      if (item.id != revoked) renamed == null ? item : _device(current: item.current, name: renamed!),
  ];

  String? revoked;
  String? renamed;
  final writes = <(String, String)>[];
  bool fail = false;

  @override
  Future<void> renameSession(String id, String name) async {
    writes.add((id, name));
    if (fail) throw const ApiException(503, 'Unavailable');
    renamed = name;
  }

  @override
  Future<void> revokeSession(String id) async {
    revoked = id;
  }

  @override
  Future<List<OnlineDevice>> devices() => online.future;
}

class _Session extends Fake implements AppSession {
  @override
  bool get isConnect => false;
  @override
  final settingsExits = SettingsExits();
  @override
  final activity = ActivityStore();
  @override
  final _Api api = _Api();
  @override
  late final queries = SessionQueries(api);
  @override
  ServerStatus? get status => null;
  @override
  Future<void> signOut() async {}

  @override
  void dispose() {
    queries.dispose();
    activity.dispose();
  }
}

Future<_Api> _mount(WidgetTester tester) async {
  final session = _Session();
  addTearDown(session.dispose);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(body: AccountSettings(session: session)),
    ),
  );
  expect(find.byType(LoadingRegion), findsOneWidget);
  expect(tester.widget<SettingsPage>(find.byType(SettingsPage)).pattern, isA<Preferences>());
  return session.api;
}

SessionInfo _device({required bool current, String name = 'Phone'}) => SessionInfo.fromJson({
  'id': 'phone',
  'name': name,
  'created_at': 1700000000,
  'last_seen': 1710000000,
  'current': current,
});

Future<_Api> _detail(WidgetTester tester, {bool current = false}) async {
  final api = await _mount(tester);
  api.online.complete([]);
  api.signedIn.complete([_device(current: current)]);
  await tester.pumpAndSettle();
  final row = find.byKey(const ValueKey('session-phone'));
  await tester.tap(find.textContaining('Phone'));
  await tester.pumpAndSettle();
  expect(row, findsNothing);
  expect(find.text('Last connected'), findsOneWidget);
  expect(find.text('First sign-in'), findsOneWidget);
  expect(find.text('Password'), findsNothing);
  return api;
}

void main() {
  testWidgets('rename validates, keeps failed drafts and refreshes the current device', (tester) async {
    final api = await _detail(tester, current: true);
    expect(find.textContaining('This device'), findsOneWidget);
    expect(find.text('Sign out'), findsNothing);
    Editing edit() => tester.widget<SettingsPage>(find.byType(SettingsPage)).pattern as Editing;
    expect(edit().onSave, isNull);
    for (final invalid in ['  ', 'a' * 81, 'unsafe\u202e']) {
      await tester.enterText(find.byType(EditableText), invalid);
      await tester.pump();
      expect(edit().onSave, isNull);
      expect(find.textContaining('Enter a device name'), findsOneWidget);
    }
    expect(api.writes, isEmpty);
    await tester.enterText(find.byType(EditableText), '  Travel  ');
    await tester.pump();
    api.fail = true;
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('Unavailable'), findsOneWidget);
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '  Travel  ');
    api.fail = false;
    final save = edit().onSave!;
    save();
    save();
    await tester.pumpAndSettle();
    expect(api.writes, [('phone', 'Travel'), ('phone', 'Travel')]);
    expect(find.text('Travel · This device'), findsOneWidget);
  });

  testWidgets('sign-out in detail respects dirty drafts and the existing named confirmation', (tester) async {
    final api = await _detail(tester);
    await tester.enterText(find.byType(EditableText), 'Travel');
    await tester.pump();
    final danger = find.ancestor(of: find.text('Sign out'), matching: find.byType(TRNavigationRow));
    expect(tester.widget<TRNavigationRow>(danger).onPressed, isNull);
    await tester.enterText(find.byType(EditableText), 'Phone');
    await tester.pumpAndSettle();
    for (final action in ['Cancel', 'Sign out']) {
      await tester.tap(find.text('Sign out'));
      await tester.pumpAndSettle();
      expect(find.text('Sign out Phone?'), findsOneWidget);
      expect(api.revoked, isNull);
      await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text(action)));
      await tester.pumpAndSettle();
    }
    expect(api.revoked, 'phone');
    expect(find.text('Phone'), findsNothing);
    expect(find.byType(EditableText), findsNothing);
  });

  testWidgets('online failure keeps pending sessions visible until they arrive', (tester) async {
    final api = await _mount(tester);
    api.online.completeError(const ApiException(503, 'Online unavailable'));
    await tester.pump();
    await tester.pump();
    expect(tester.widget<SettingsPage>(find.byType(SettingsPage)).error, 'Online unavailable');
    expect(find.byType(LoadingRegion), findsOneWidget);

    api.signedIn.complete([
      SessionInfo.fromJson({
        'id': 'phone',
        'name': 'Phone',
        'created_at': 1,
        'last_seen': 2,
        'current': false,
      }),
    ]);
    await tester.pumpAndSettle();
    expect(find.byType(LoadingRegion), findsNothing);
    expect(find.text('Phone'), findsOneWidget);
  });

  testWidgets('session failure ends the placeholder even while online devices are pending', (tester) async {
    final api = await _mount(tester);
    api.signedIn.completeError(const ApiException(503, 'Sessions unavailable'));
    await tester.pump();
    await tester.pump();
    expect(find.byType(LoadingRegion), findsNothing);
    expect(tester.widget<SettingsPage>(find.byType(SettingsPage)).error, 'Sessions unavailable');

    api.online.completeError(const ApiException(503, 'Online unavailable'));
    await tester.pumpAndSettle();
    expect(tester.widget<SettingsPage>(find.byType(SettingsPage)).error, 'Sessions unavailable');
  });
}
