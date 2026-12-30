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
  Future<List<SessionInfo>> sessions() => signedIn.future;

  @override
  Future<List<OnlineDevice>> devices() => online.future;
}

class _Session extends Fake implements AppSession {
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
  expect((tester.widget<SettingsPage>(find.byType(SettingsPage)).pattern as Collection).create, isNull);
  return session.api;
}

void main() {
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
