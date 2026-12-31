import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/connect/login_invite.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

String _sample(int n) => base64Url.encode(List.filled(32, n)).replaceAll('=', '');

class LoginFixture {
  final account = AccountInfo.fromJson({
    'id': 'example',
    'email': 'minji@example.invalid',
    'display_name': '민지',
    'role': 'user',
    'status': 'active',
  });
  final invite = ConnectInvite.fromJson({
    'v': 1,
    'server_name': '우리 집 Unum',
    'server_id': '01234567-0123-4123-8123-012345678901',
    'invite_id': '01234567-0123-4123-8123-012345678902',
    'secret': _sample(7),
    'fingerprint': _sample(8),
    'expires_at': DateTime.now().millisecondsSinceEpoch ~/ 1000 + 120,
    'relay_url': 'https://relay.invalid',
    'remote': true,
    'push': false,
  });
  String fingerprint = _sample(9);
  final requests = <String>[];
  final writes = <Object?>[];
  bool failIssue = false;
  late final api = CoreApi(const CoreConfig(baseUrl: 'https://home.invalid'), client: MockClient(_respond));
  Future<http.Response> _respond(http.Request request) async {
    final path = request.url.path;
    requests.add('${request.method} $path');
    if (request.body.isNotEmpty) writes.add(jsonDecode(request.body));
    if (request.method == 'DELETE' || path.endsWith('/approve')) return http.Response('', 204);
    final issue = request.method == 'POST';
    if (issue && failIssue) return http.Response('', 500);
    return http.Response(
      jsonEncode({
        'id': invite.inviteId,
        'expires_at': invite.expiresAt,
        if (issue)
          'link': invite.toLink()
        else ...{
          'name': 'Pixel 9 · Android',
          'fingerprint': fingerprint,
          'approved': false,
          'remote': true,
          'push': false,
        },
      }),
      issue ? 201 : 200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  Widget get home => Scaffold(
    body: Center(
      child: Builder(
        builder: (context) => TRButton(
          onPressed: () => showLoginInvite(context, api, account),
          child: Text(context.l10n.linkDevice),
        ),
      ),
    ),
  );
  Future<AppLocalizations> open(WidgetTester t) async {
    await t.pumpAndSettle();
    final l = t.element(find.byType(TRButton)).l10n;
    await t.tap(find.text(l.linkDevice));
    await t.pumpAndSettle();
    expect(requests, ['POST /api/connect/invites']);
    expect(writes.single, {'push': false, 'remote': true, 'include_server_name': true});
    expect(find.text(account.email), findsOneWidget);
    return l;
  }

  Future<void> claim(WidgetTester t) async {
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(find.text(account.email), findsOneWidget);
    expect(find.textContaining('Pixel 9'), findsOneWidget);
    expect(find.textContaining('Android'), findsOneWidget);
    expect(find.textContaining(RegExp(r'\b[0-9]{3} [0-9]{3}\b')), findsNothing);
  }
}
