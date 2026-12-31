import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/vault_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    activity.resources.reload = null;
  }
  @override
  final _Api api = _Api();
}

SecretInfo _entry(String kind, String name, String origin) => SecretInfo.fromJson({
  'id': kind,
  'kind': kind,
  'name': name,
  'origins': [origin, if (kind == 'api_token') 'https://extra.example.test'],
  'fields': switch (kind) {
    'login' => ['username', 'password'],
    'api_token' => ['token'],
    _ => <String>[],
  },
  'created_at': 1762000000,
  'updated_at': 1765000000,
});

class _Api extends Fake implements CoreApi {
  final entries = [
    _entry('login', 'Work mail', 'tls://mail.example.test:993'),
    _entry('api_token', 'Reports', 'https://reports.example.test'),
    _entry('o_auth', 'Calendar', 'https://calendar.example.test'),
  ];
  final checks = <String>[];
  bool offline = false;
  @override
  Future<List<SecretInfo>> secrets() async => List.of(entries);
  @override
  Future<List<SecretUsage>> secretUsage(String id) async {
    checks.add(id);
    if (offline) throw const ApiException(503, 'Offline');
    return const [SecretUsage('capsule', 'Daily digest'), SecretUsage('mcp', 'Inbox')];
  }

  @override
  Future<void> removeSecret(SecretInfo secret) async => entries.remove(secret);
  @override
  Future<SecretInfo> updateSecret(
    SecretInfo secret, {
    required String name,
    List<String>? origins,
    Map<String, String>? fields,
  }) async {
    expect(fields, isNull);
    return entries[entries.indexOf(secret)] = _entry(secret.kind, name, secret.origins.first);
  }
}

Future<_Session> _open(WidgetTester t) async {
  final session = _Session();
  addTearDown(session.dispose);
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(body: VaultSettings(session: session)),
    ),
  );
  await t.pumpAndSettle();
  return session;
}

Future<void> _tap(WidgetTester t, Finder target) async {
  await t.ensureVisible(target);
  await t.pumpAndSettle();
  await t.tap(target);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('Vault combines kind filter and case insensitive origin search', (t) async {
    await _open(t);
    final l = t.element(find.byType(VaultSettings)).l10n;
    await t.tap(find.byIcon(LucideIcons.listFilter));
    await t.pumpAndSettle();
    await t.tap(find.text(l.vaultAPIToken));
    await t.pumpAndSettle();
    expect(find.text('Calendar'), findsNothing);
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'mail');
    await t.pumpAndSettle();
    expect(find.text(l.vaultNoMatches), findsOneWidget);
    await t.enterText(find.byType(EditableText), 'EXTRA.EXAMPLE.TEST');
    await t.pumpAndSettle();
    expect(find.text('Reports'), findsOneWidget);
    expect(find.text('Work mail'), findsNothing);
  });
  testWidgets('Vault opens routed settings and creation, Back returns to the list', (t) async {
    const path = '/settings/vault';
    final session = DemoSession('settings.vault', path, AppStage.ready);
    addTearDown(session.dispose);
    final router = buildRouter(session);
    addTearDown(router.dispose);
    await t.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(VaultSettings)).l10n;
    final entry = session.backend.fixtures.secrets.first;
    final row = find.text(entry['name'] as String);
    await _tap(t, row);
    expect(router.routeInformationProvider.value.uri.path, '$path/${entry['id']}');
    expect(find.text(l.vaultUsedBy), findsOneWidget);
    expect(find.text(l.commonDelete), findsOneWidget);
    await t.enterText(find.byType(EditableText).first, 'Draft name');
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text(l.discardChanges), findsOneWidget);
    await _tap(t, find.text(l.commonDiscard));
    await t.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, path);
    expect(row, findsOneWidget);
    await _tap(t, find.descendant(of: find.byType(VaultSettings), matching: find.byIcon(LucideIcons.plus)));
    expect(router.routeInformationProvider.value.uri.path, '$path/new');
    expect(find.text(l.vaultUsedBy), findsNothing);
    expect(find.text(l.commonDelete), findsNothing);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(router.routeInformationProvider.value.uri.path, path);
    expect(row, findsOneWidget);
  });
  testWidgets('Vault + opens creation', (t) async {
    final session = await _open(t);
    final l = t.element(find.byType(VaultSettings)).l10n;
    await t.tap(find.byIcon(LucideIcons.plus));
    await t.pumpAndSettle();
    expect(find.text(l.vaultEditorAdd), findsOneWidget);
    expect(find.text(l.vaultUsedBy), findsNothing);
    expect(find.text(l.commonDelete), findsNothing);
    expect(session.api.checks, isEmpty);
  });
  testWidgets('Vault rows open editable settings directly, with usage and deletion below the form', (
    t,
  ) async {
    final session = await _open(t);
    final l = t.element(find.byType(VaultSettings)).l10n;
    expect(find.byIcon(LucideIcons.ellipsis), findsNothing);
    expect(find.descendant(of: find.byType(TRNavigationRow), matching: find.byType(TRMenu)), findsNothing);
    expect(session.api.checks, isEmpty);
    await _tap(t, find.text('Reports'));
    expect(find.byType(TRDialog), findsNothing);
    final name = find.byType(EditableText).first;
    expect(t.widget<EditableText>(name).controller.text, 'Reports');
    expect(session.api.checks, ['api_token']);
    final usage = find.text(l.vaultUsedBy);
    expect(t.getTopLeft(usage).dy, greaterThan(t.getBottomLeft(find.byType(TRSwitch)).dy));
    expect(t.getTopLeft(find.text(l.commonDelete)).dy, greaterThan(t.getBottomLeft(usage).dy));
    expect(find.textContaining('Daily digest'), findsOneWidget);
    final delete = find.ancestor(of: find.text(l.commonDelete), matching: find.byType(TRNavigationRow));
    expect(find.ancestor(of: delete, matching: find.byType(TRSettingsGroup)), findsOneWidget);
    final staleDelete = t.widget<TRNavigationRow>(delete).onPressed!;
    await t.enterText(name, 'Team reports');
    await t.pumpAndSettle();
    expect(t.widget<TRNavigationRow>(delete).onPressed, isNull);
    staleDelete();
    await t.pumpAndSettle();
    expect(session.api.checks, ['api_token']);
    await _tap(t, find.byIcon(LucideIcons.save));
    expect(find.text('Team reports'), findsOneWidget);
    expect(find.text('Reports'), findsNothing);
    expect(find.text('Work mail'), findsOneWidget);
  });
  testWidgets('Settings retry usage, recheck before deletion and respect cancellation', (t) async {
    final session = await _open(t);
    final l = t.element(find.byType(VaultSettings)).l10n;
    session.api.offline = true;
    await t.tap(find.text('Work mail'));
    await t.pumpAndSettle();
    expect(find.text(l.vaultUsageError), findsOneWidget);
    session.api.offline = false;
    await _tap(t, find.text(l.commonTryAgain));
    expect(find.text(l.vaultActivity), findsOneWidget);
    for (final action in [l.commonCancel, l.commonDelete]) {
      await _tap(t, find.text(l.commonDelete));
      expect(find.textContaining(l.vaultImpact), findsOneWidget);
      expect(find.textContaining('Daily digest'), findsWidgets);
      expect(session.api.entries, hasLength(3));
      await t.tap(find.text(action).last);
      await t.pumpAndSettle();
    }
    expect(session.api.checks, List.filled(4, 'login'));
    expect(find.text('Work mail'), findsNothing);
    expect(session.api.entries, hasLength(2));
  });
  testWidgets('Capsule settings forbid deletion and return renamed metadata', (t) async {
    final session = await _open(t);
    final context = t.element(find.byType(VaultSettings));
    final result = showVaultDetails(context, session, session.api.entries.first, allowDelete: false);
    await t.pumpAndSettle();
    expect(find.text(context.l10n.commonDelete), findsNothing);
    expect(find.text(context.l10n.vaultUsedBy), findsOneWidget);
    await t.enterText(find.byType(EditableText).first, 'Team mail');
    await t.pumpAndSettle();
    await _tap(t, find.byIcon(LucideIcons.save));
    expect(find.byType(VaultSettings), findsOneWidget);
    expect((await result)?.name, 'Team mail');
  });
}
