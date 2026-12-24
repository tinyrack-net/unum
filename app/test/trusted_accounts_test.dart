import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/login_page.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/session.dart';

void main() {
  test('account API keeps auth tokens separate and sends only changed admin fields', () async {
    const email = 'alex@example.test';
    const user = {'id': 'a', 'email': email, 'display_name': 'Alex', 'role': 'user', 'status': 'active'};
    final calls = <String, dynamic>{};
    final api = CoreApi(
      const CoreConfig(baseUrl: 'https://example.test'),
      client: MockClient((request) async {
        final route = '${request.method} ${request.url.path}';
        calls[route] = request.body.isEmpty ? null : jsonDecode(request.body);
        final result = switch (route) {
          'POST /api/setup' || 'POST /api/auth/login' => {'token': 'test'},
          'GET /api/admin/users' => [user],
          'DELETE /api/admin/users/a/sessions' || 'POST /api/auth/reset' => null,
          'POST /api/admin/users/a/password-reset' => {'code': 'demo'},
          _ => user,
        };
        return result == null ? http.Response('', 204) : http.Response(jsonEncode(result), 200);
      }),
    );
    expect(
      await api.setup(
        email: email,
        setupCode: 'demo',
        password: 'test-only',
        useServerKey: false,
        deviceName: 'demo',
      ),
      'test',
    );
    expect(await api.login(email: email, password: 'test-only', deviceName: 'demo'), 'test');
    final legacy = await api.me();
    expect(legacy.role, AccountRole.user);
    expect(legacy.hasPassword, isFalse);
    expect(legacy.hasOidc, isFalse);
    await api.updateProfile(email: email, displayName: 'Alex');
    expect((await api.users()).single.status, AccountStatus.active);
    await api.createUser(email: email, displayName: 'Alex', role: AccountRole.user, password: 'test-only');
    await api.updateUser('a', role: AccountRole.admin, status: AccountStatus.disabled);
    await api.revokeUserSessions('a');
    await api.resetPassword(email: email, code: await api.issueResetCode('a'), password: 'test-only');
    expect(calls['POST /api/setup']['email'], email);
    expect(calls['POST /api/auth/login']['email'], email);
    expect(calls['PATCH /api/me'], {'email': email, 'display_name': 'Alex'});
    expect(calls['POST /api/admin/users'], {
      'email': email,
      'display_name': 'Alex',
      'role': 'user',
      'password': 'test-only',
    });
    expect(calls['PATCH /api/admin/users/a'], {'role': 'admin', 'status': 'disabled'});
    expect(calls, contains('DELETE /api/admin/users/a/sessions'));
    expect(calls['POST /api/auth/reset'], {'email': email, 'code': 'demo', 'password': 'test-only'});
  });
  testWidgets('redeeming a code returns to login without retaining credentials', (t) async {
    final session = DemoSession('auth.login', '/login', AppStage.login);
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: LoginPage(
          config: session.config!,
          status: session.status!,
          onSignedIn: (_) => fail('unexpected login'),
        ),
      ),
    );
    await t.pumpAndSettle();
    final fields = find.byType(EditableText);
    await t.enterText(fields.first, 'alex@example.test');
    final reset = find.widgetWithText(TRButton, 'Reset password');
    await t.tap(reset);
    await t.pumpAndSettle();
    await t.enterText(fields.at(1), 'demo-only');
    await t.enterText(fields.last, 'new-test-password');
    await t.pump();
    await t.tap(reset);
    await t.pumpAndSettle();
    expect(find.text('Password changed.'), findsOneWidget);
    expect(t.widget<EditableText>(fields.first).controller.text, 'alex@example.test');
    expect(t.widget<EditableText>(fields.at(1)).controller.text, isEmpty);
  });
  for (final (mode, target, reset) in [
    ('mixed', 'Sam Park', false),
    ('mixed', 'Jules Lee', true),
    ('oidc', 'Jules Lee', false),
    (null, 'Jules Lee', false),
  ]) {
    testWidgets('account actions and search respect $mode policy for $target', (t) async {
      final session = DemoSession('settings.account', '/settings/account', AppStage.ready);
      addTearDown(session.dispose);
      session.status = mode == null
          ? null
          : ServerStatus.fromJson({
              ...session.backend.status,
              'auth': {'mode': mode},
            });
      final me = await session.api.me();
      final users = await session.api.users();
      final l = lookupAppLocalizations(const Locale('en'));
      bool matches(AccountInfo? account, String query) => SettingsCategoryList(
        session: session,
        account: account,
        query: query,
      ).matches(SettingsCategory.account, l);
      expect(matches(null, l.settingsChangePassword), isFalse);
      expect(matches(me, l.settingsChangePassword), mode == 'mixed');
      expect(matches(me, l.accountCreate), mode == 'mixed');
      expect(matches(users.last, l.settingsChangePassword), isFalse);
      expect(matches(users.last, l.accountCreate), isFalse);
      expect(matches(users.last, 'OIDC'), isTrue);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(body: AccountSettings(session: session)),
        ),
      );
      expect(find.text('Change password'), findsNothing);
      await t.pumpAndSettle();
      expect(find.text('Password + OIDC'), findsOneWidget);
      expect(find.text('Change password'), mode == 'mixed' ? findsOneWidget : findsNothing);
      expect(find.text('Create user'), mode == 'mixed' ? findsOneWidget : findsNothing);
      final row = find.ancestor(of: find.text(target), matching: find.byType(TRNavigationRow));
      final menu = find.descendant(of: row, matching: find.byType(TRMenu));
      await t.ensureVisible(menu);
      await t.tap(menu);
      await t.pumpAndSettle();
      expect(find.text('Issue reset code'), reset ? findsOneWidget : findsNothing);
      expect(find.text('Edit user'), findsOneWidget);
    });
  }
  testWidgets('admin can edit profile and create a user; user does not see management', (t) async {
    for (final admin in [true, false]) {
      final session = DemoSession('settings.account', '/settings/account', AppStage.ready);
      addTearDown(session.dispose);
      if (!admin) {
        session.backend.resources['/api/me'] =
            (session.backend.resources['/api/admin/users'] as List).last as Object;
      }
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: AccountSettings(key: UniqueKey(), session: session),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('User management'), admin ? findsOneWidget : findsNothing);
      if (!admin) {
        expect(find.text('OIDC'), findsOneWidget);
        expect(find.text('Change password'), findsNothing);
        continue;
      }
      await t.tap(find.text('Edit profile'));
      await t.pumpAndSettle();
      final fields = find.byType(EditableText);
      await t.enterText(fields.last, 'Changed');
      await t.tap(find.text('Save'));
      await t.pumpAndSettle();
      expect((await session.api.me()).displayName, 'Changed');
      final row = find.ancestor(of: find.text('Jules Lee'), matching: find.byType(TRNavigationRow));
      final menu = find.descendant(of: row, matching: find.byType(TRMenu));
      await t.ensureVisible(menu);
      await t.tap(menu);
      await t.pumpAndSettle();
      expect(find.text('Sign out all devices'), findsOneWidget);
      expect(find.text('Edit user'), findsOneWidget);
      await t.tap(find.text('Issue reset code'));
      await t.pumpAndSettle();
      expect(find.text('jules@example.test'), findsOneWidget);
      await t.tap(find.widgetWithText(TRButton, 'Issue reset code'));
      await t.pumpAndSettle();
      expect(find.text('Reset code'), findsOneWidget);
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();
      await t.tap(find.text('Create user'));
      await t.pumpAndSettle();
      final l = t.element(fields.first).l10n;
      final role = find.byType(TRSelect<AccountRole>);
      expect(t.widget<TRSelect<AccountRole>>(role).inlineValue, isTrue);
      final access = find.ancestor(of: role, matching: find.byType(TRSettingsForm));
      expect(access, findsOneWidget);
      expect(find.descendant(of: access, matching: fields), findsNothing);
      expect(find.text(l.setupLength), findsOneWidget);
      final create = find.widgetWithText(TRButton, l.accountCreate);
      await t.tap(create);
      await t.pumpAndSettle();
      expect(t.widget<TRTextField>(find.byType(TRTextField).first).errorText, l.authInvalidEmail);
      expect(find.text(l.authInvalidEmail), findsOneWidget);
      await t.enterText(fields.first, 'new@example.test');
      await t.pumpAndSettle();
      expect(find.text(l.authInvalidEmail), findsNothing);
      await t.tap(create);
      await t.pumpAndSettle();
      expect(t.widget<TRTextField>(find.byType(TRTextField).at(1)).errorText, l.accountInvalidName);
      await t.enterText(fields.at(1), 'New user');
      await t.enterText(fields.last, 'demo-only');
      await t.tap(find.widgetWithText(TRButton, 'Create user'));
      await t.pumpAndSettle();
      expect(find.text('New user'), findsOneWidget);
      final created = (await session.api.users()).last;
      expect(created.hasPassword, isTrue);
      expect(created.hasOidc, isFalse);
    }
  });
}
