import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/vault_page.dart';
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
  'origin': origin,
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
  int checks = 0;
  bool offline = false;
  @override
  Future<List<SecretInfo>> secrets() async => List.of(entries);
  @override
  Future<List<SecretUsage>> secretUsage(String id) async {
    checks++;
    if (offline) throw const ApiException(503, 'Offline');
    return const [SecretUsage('capsule', 'Daily digest'), SecretUsage('mcp', 'Inbox')];
  }

  @override
  Future<void> removeSecret(SecretInfo secret) async => entries.remove(secret);
  @override
  Future<SecretInfo> updateSecret(
    SecretInfo secret, {
    required String name,
    Map<String, String>? fields,
  }) async {
    expect(fields, isNull);
    return _entry(secret.kind, name, secret.origin);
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
    await t.enterText(find.byType(EditableText), 'EXAMPLE.TEST');
    await t.pumpAndSettle();
    expect(find.text('Reports'), findsOneWidget);
    expect(find.text('Work mail'), findsNothing);
  });
  testWidgets('Vault + opens creation', (t) async {
    await _open(t);
    final l = t.element(find.byType(VaultSettings)).l10n;
    await t.tap(find.byIcon(LucideIcons.plus));
    await t.pumpAndSettle();
    expect(find.text(l.vaultEditorAdd), findsOneWidget);
  });
  testWidgets('Details retry usage, recheck before deletion and respect cancellation', (t) async {
    final session = await _open(t);
    final l = t.element(find.byType(VaultSettings)).l10n;
    session.api.offline = true;
    await t.tap(find.text('Work mail'));
    await t.pumpAndSettle();
    expect(find.text(l.vaultUsageError), findsOneWidget);
    session.api.offline = false;
    await t.tap(find.text(l.commonTryAgain));
    await t.pumpAndSettle();
    expect(find.text(l.vaultFieldNames), findsOneWidget);
    for (final action in [l.commonCancel, l.commonDelete]) {
      await t.tap(find.text(l.commonDelete));
      await t.pumpAndSettle();
      expect(find.textContaining(l.vaultImpact), findsOneWidget);
      expect(find.textContaining('Daily digest'), findsWidgets);
      expect(session.api.entries, hasLength(3));
      await t.tap(find.text(action).last);
      await t.pumpAndSettle();
    }
    expect(session.api.checks, 4);
    expect(find.text('Work mail'), findsNothing);
    expect(session.api.entries, hasLength(2));
  });
  testWidgets('Capsule details forbid deletion and return renamed metadata', (t) async {
    final session = await _open(t);
    final context = t.element(find.byType(VaultSettings));
    final result = showVaultDetails(context, session, session.api.entries.first, allowDelete: false);
    await t.pumpAndSettle();
    expect(find.text(context.l10n.commonDelete), findsNothing);
    await t.tap(find.text(context.l10n.commonEdit));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'Team mail');
    await t.pumpAndSettle();
    await t.tap(find.text(context.l10n.commonSave));
    await t.pumpAndSettle();
    expect((await result)?.name, 'Team mail');
  });
}
