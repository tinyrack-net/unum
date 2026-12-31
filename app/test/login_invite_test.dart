import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/qr.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'login_fixture.dart';

void main() {
  late LoginFixture f;
  Future<AppLocalizations> open(WidgetTester t, {bool fail = false}) async {
    f = LoginFixture()..failIssue = fail;
    await t.pumpWidget(
      MaterialApp(localizationsDelegates: appDelegates, theme: TinyrackTheme.light(), home: f.home),
    );
    return f.open(t);
  }

  testWidgets('personal login auto-issues once and approves the reviewed fingerprint only', (t) async {
    final l = await open(t);
    expect(find.byType(ConnectInviteQr), findsOneWidget);
    expect(find.text(l.linkAllow), findsNothing);
    await f.claim(t);
    expect(find.byType(ConnectInviteQr), findsNothing);
    expect(find.textContaining('unum://'), findsNothing);
    await t.tap(find.text(l.linkAllow));
    await t.pumpAndSettle();
    expect(f.requests.last, 'POST /api/connect/invites/${f.invite.inviteId}/approve');
    expect(f.writes.last, {'fingerprint': f.fingerprint});
    expect(find.text(l.connectApproved), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('removing the QR screen invalidates an unused invite once', (t) async {
    await open(t);
    await t.pumpWidget(const SizedBox.shrink());
    await t.pumpAndSettle();
    expect(f.requests.where((r) => r.startsWith('DELETE ')), [
      'DELETE /api/connect/invites/${f.invite.inviteId}',
    ]);
    expect(f.requests.any((r) => r.endsWith('/approve')), isFalse);
  });
  testWidgets('invalid fingerprint never enables approval without a comparison code', (t) async {
    final l = await open(t);
    f.fingerprint = 'invalid';
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(find.text(l.linkAllow), findsNothing);
    expect(find.text(l.connectFailure), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('reject cancels the invitation without approving', (t) async {
    final l = await open(t);
    await f.claim(t);
    await t.tap(find.text(l.linkReject));
    await t.pumpAndSettle();
    expect(f.requests.last, 'DELETE /api/connect/invites/${f.invite.inviteId}');
    expect(f.writes, hasLength(1));
    expect(find.text(f.account.email), findsNothing);
  });
  testWidgets('claim replacement fails closed', (t) async {
    final l = await open(t);
    await f.claim(t);
    f.fingerprint = base64Url.encode(List.filled(32, 10)).replaceAll('=', '');
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(find.text(l.linkAllow), findsNothing);
    expect(find.text(l.connectFailure), findsOneWidget);
    expect(f.writes, hasLength(1));
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('uncertain issuance is not automatically repeated', (t) async {
    final l = await open(t, fail: true);
    await t.pump(const Duration(seconds: 10));
    expect(find.text(l.linkNew), findsOneWidget);
    expect(f.requests, hasLength(1));
    expect(find.byType(ConnectInviteQr), findsNothing);
  });
}
