import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:unum_app/src/router.dart';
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

Future<GoRouter> _open(WidgetTester t, DemoSession session) async {
  final path = Routes.settingsCategory(SettingsCategory.account);
  final router = GoRouter(
    initialLocation: path,
    routes: [
      for (final category in [SettingsCategory.account, SettingsCategory.users])
        GoRoute(
          path: Routes.settingsCategory(category),
          builder: (_, _) => Scaffold(
            body: category == SettingsCategory.users
                ? UserManagementSettings(session: session)
                : AccountSettings(session: session),
          ),
          routes: [
            GoRoute(
              path: ':id',
              onExit: (_, _) => session.settingsExits.check(SettingsDraft.account),
              builder: (_, state) => Scaffold(
                body: AccountSettingsPage(
                  session: session,
                  management: category == SettingsCategory.users,
                  id: state.pathParameters['id']!,
                  leading: const SettingsUp(),
                ),
              ),
            ),
          ],
        ),
    ],
  );
  addTearDown(router.dispose);
  await t.pumpWidget(
    MaterialApp.router(
      key: UniqueKey(),
      routerConfig: router,
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
    ),
  );
  return router;
}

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
      await api.setup(email: email, setupCode: 'demo', password: 'test-only', deviceName: 'demo'),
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
      bool matches(
        AccountInfo? account,
        String query, [
        SettingsCategory category = SettingsCategory.account,
      ]) => SettingsCategoryList(session: session, account: account, query: query).matches(category, l);
      expect(matches(null, l.settingsChangePassword), isFalse);
      expect(matches(me, l.settingsChangePassword), mode == 'mixed');
      expect(matches(me, l.accountCreate), isFalse);
      expect(matches(me, l.accountCreate, SettingsCategory.users), mode == 'mixed');
      expect(matches(users.last, l.accountUsers, SettingsCategory.users), isFalse);
      expect(matches(users.last, l.settingsChangePassword), isFalse);
      expect(matches(users.last, l.accountCreate, SettingsCategory.users), isFalse);
      expect(matches(users.last, 'OIDC'), isTrue);
      final router = await _open(t, session);
      expect(find.text('Change password'), findsNothing);
      await t.pumpAndSettle();
      expect(find.text('Password + OIDC'), findsOneWidget);
      expect(find.text('Change password'), mode == 'mixed' ? findsOneWidget : findsNothing);
      expect(find.byIcon(LucideIcons.plus), findsNothing);
      expect(find.text(target), findsNothing);
      router.go(Routes.settingsCategory(SettingsCategory.users));
      await t.pumpAndSettle();
      expect(find.widgetWithText(TRNavigationRow, 'Create user'), findsNothing);
      expect(find.byIcon(LucideIcons.plus), mode == 'mixed' ? findsOneWidget : findsNothing);
      final row = find.ancestor(of: find.text(target), matching: find.byType(TRNavigationRow));
      expect(find.descendant(of: row, matching: find.byType(TRMenu)), findsNothing);
      await t.ensureVisible(row);
      await t.tap(row);
      await t.pumpAndSettle();
      expect(find.text('Issue reset code'), reset ? findsOneWidget : findsNothing);
      expect(find.text('Edit user'), findsOneWidget);
      if (mode != 'mixed') {
        router.go(Routes.settingsCategory(SettingsCategory.account));
        await t.pumpAndSettle();
        router.go(Routes.detail(SettingsCategory.users, 'new'));
        await t.pumpAndSettle();
        expect(find.byType(AccountSettingsPage), findsNothing);
      }
    });
  }
  testWidgets('user creation rechecks admin access after opening management', (t) async {
    final session = DemoSession('settings.account', '/settings/account', AppStage.ready);
    addTearDown(session.dispose);
    final router = await _open(t, session);
    await t.pumpAndSettle();
    router.go(Routes.settingsCategory(SettingsCategory.users));
    await t.pumpAndSettle();
    session.backend.resources['/api/me'] =
        (session.backend.resources['/api/admin/users'] as List).last as Object;
    await t.tap(find.byIcon(LucideIcons.plus));
    await t.pumpAndSettle();
    expect(find.byType(AccountSettings), findsOneWidget);
    expect(find.byType(AccountSettingsPage), findsNothing);
    expect(find.byType(UserManagementSettings), findsNothing);
  });
  testWidgets('admin can edit profile and create a user; user does not see management', (t) async {
    for (final admin in [true, false]) {
      final session = DemoSession('settings.account', '/settings/account', AppStage.ready);
      addTearDown(session.dispose);
      if (!admin) {
        session.backend.resources['/api/me'] =
            (session.backend.resources['/api/admin/users'] as List).last as Object;
      }
      final router = await _open(t, session);
      await t.pumpAndSettle();
      expect(find.text('User management'), findsNothing);
      expect(find.byIcon(LucideIcons.plus), findsNothing);
      expect(find.text('Alex Kim'), findsNothing);
      if (!admin) {
        expect(find.text('OIDC'), findsOneWidget);
        expect(find.text('Change password'), findsNothing);
        final other = (await session.api.users()).first.id;
        for (final route in [
          Routes.settingsCategory(SettingsCategory.users),
          Routes.detail(SettingsCategory.users, (await session.api.me()).id),
          for (final category in [SettingsCategory.account, SettingsCategory.users]) ...[
            Routes.detail(category, 'new'),
            Routes.detail(category, other),
          ],
        ]) {
          router.go(route);
          await t.pumpAndSettle();
          expect(find.byType(AccountSettingsPage), findsNothing);
          expect(find.byType(AccountSettings), findsOneWidget);
        }
        continue;
      }
      await t.tap(find.text('Edit profile'));
      await t.pumpAndSettle();
      final fields = find.byType(EditableText);
      expect(find.byType(TRSelect<AccountRole>), findsNothing);
      expect(find.text('Sign out all devices'), findsNothing);
      await t.enterText(fields.last, 'Changed');
      await t.pumpAndSettle();
      await t.tap(find.byIcon(LucideIcons.save));
      await t.pumpAndSettle();
      expect((await session.api.me()).displayName, 'Changed');
      expect(find.byType(AccountSettings), findsOneWidget);
      router.go(Routes.settingsCategory(SettingsCategory.users));
      await t.pumpAndSettle();
      expect(find.text('User management'), findsOneWidget);
      expect(find.text('Changed'), findsNothing);
      expect(find.text('Edit profile'), findsNothing);
      expect(find.byIcon(LucideIcons.plus), findsOneWidget);
      final row = find.ancestor(of: find.text('Jules Lee'), matching: find.byType(TRNavigationRow));
      expect(find.descendant(of: row, matching: find.byType(TRMenu)), findsNothing);
      await t.ensureVisible(row);
      await t.tap(row);
      await t.pumpAndSettle();
      expect(find.text('Sign out all devices'), findsOneWidget);
      expect(find.text('Edit user'), findsOneWidget);
      await t.tap(find.text('Issue reset code'));
      await t.pumpAndSettle();
      expect(find.text('jules@example.test'), findsNWidgets(2));
      await t.tap(find.widgetWithText(TRButton, 'Issue reset code'));
      await t.pumpAndSettle();
      expect(find.text('Reset code'), findsOneWidget);
      await t.tap(find.text('Close'));
      await t.pumpAndSettle();
      for (final name in [' ', 'Changed user']) {
        await t.enterText(fields.at(1), name);
        await t.pumpAndSettle();
        for (final label in ['Sign out all devices', 'Issue reset code']) {
          expect(t.widget<TRNavigationRow>(find.widgetWithText(TRNavigationRow, label)).onPressed, isNull);
        }
      }
      await t.pumpAndSettle();
      await t.tap(find.byIcon(LucideIcons.save));
      await t.pumpAndSettle();
      expect(find.text('Changed user'), findsOneWidget);
      await t.tap(find.byIcon(LucideIcons.plus));
      await t.pumpAndSettle();
      final l = t.element(fields.first).l10n;
      final role = find.byType(TRSelect<AccountRole>);
      expect(t.widget<TRSelect<AccountRole>>(role).inlineValue, isTrue);
      final access = find.ancestor(of: role, matching: find.byType(TRSettingsForm));
      expect(access, findsOneWidget);
      expect(find.descendant(of: access, matching: fields), findsNothing);
      expect(find.text(l.setupLength), findsOneWidget);
      final create = find.byIcon(LucideIcons.save);
      await t.enterText(fields.first, 'invalid');
      await t.pumpAndSettle();
      router.go(Routes.settingsCategory(SettingsCategory.account));
      await t.pumpAndSettle();
      expect(find.text(l.discardChanges), findsOneWidget);
      await t.tap(find.text(l.commonCancel));
      await t.pumpAndSettle();
      expect(
        t.widget<TRIconButton>(find.ancestor(of: create, matching: find.byType(TRIconButton))).onPressed,
        isNull,
      );
      expect(t.widget<TRTextField>(find.byType(TRTextField).first).errorText, l.authInvalidEmail);
      expect(find.text(l.authInvalidEmail), findsOneWidget);
      await t.enterText(fields.at(1), ' ');
      await t.enterText(fields.first, 'new@example.test');
      await t.pumpAndSettle();
      expect(find.text(l.authInvalidEmail), findsNothing);
      expect(
        t.widget<TRIconButton>(find.ancestor(of: create, matching: find.byType(TRIconButton))).onPressed,
        isNull,
      );
      expect(t.widget<TRTextField>(find.byType(TRTextField).at(1)).errorText, l.accountInvalidName);
      await t.enterText(fields.at(1), 'New user');
      await t.enterText(fields.last, 'short');
      await t.pumpAndSettle();
      expect(t.widget<TRTextField>(find.byType(TRTextField).last).errorText, l.setupShort);
      await t.enterText(fields.last, 'demo-only');
      await t.pumpAndSettle();
      await t.tap(create);
      await t.pumpAndSettle();
      expect(find.text('New user'), findsOneWidget);
      final created = (await session.api.users()).last;
      expect(created.hasPassword, isTrue);
      expect(created.hasOidc, isFalse);
    }
  });
}
