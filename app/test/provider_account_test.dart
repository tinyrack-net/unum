import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unum_app/src/core_client.dart';

void main() {
  test('account sign-in rejects unexpected origins and keeps callback out of the URL', () async {
    for (final vendor in ['codex', 'claude']) {
      final root = '/api/settings/providers/accounts/$vendor';
      final origin = vendor == 'codex' ? 'auth.openai.com' : 'claude.ai';
      var host = '$origin.invalid';
      final api = CoreApi(
        const CoreConfig(baseUrl: 'https://unum.example'),
        client: MockClient((req) async {
          expect(req.method, 'POST');
          expect(req.url.query, isEmpty);
          if (req.url.path == '$root/start') {
            return http.Response(jsonEncode({'url': 'https://$host/oauth/authorize'}), 200);
          }
          expect(req.url.path, '$root/save');
          expect(jsonDecode(req.body)['callback'], 'fixture#state');
          return http.Response('{"providers":[],"presets":[]}', 200);
        }),
      );
      await expectLater(api.startProviderAccount(vendor), throwsFormatException);
      host = origin;
      expect((await api.startProviderAccount(vendor)).host, origin);
      await api.saveProviderAccount(vendor, name: 'Test', model: 'mock', callback: 'fixture#state');
    }
  });
}
