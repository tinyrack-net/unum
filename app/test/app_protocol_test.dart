import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  const config = CoreConfig(baseUrl: 'https://example.invalid', token: 'test');
  final fixture = File('../scripts/ui/status.json').readAsStringSync();

  test('direct handshake reads the Rust response independent of package version', () async {
    var successes = 0;
    final api = CoreApi(
      config,
      onSuccess: () => successes++,
      client: MockClient((request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/api/status');
        expect(request.headers, isNot(contains('authorization')));
        return http.Response(fixture, 200);
      }),
    );
    final status = await api.status();
    expect(successes, 1);
    expect(status.protocolVersion, appProtocolVersion);
    expect(status.authMode, 'password');
    expect(status.llmDefaults.presets, isEmpty);
    expect(status.llmDefaults.hasKey, isFalse);
    expect(status.setupMobileSupported, isFalse);
    expect(status.version, 'test');
  });

  test('setup retains the handshake but clears the temporary offer', () {
    final status = ServerStatus.fromJson({
      ...jsonDecode(fixture) as Map<String, dynamic>,
      'configured': false,
      'auth': {'mode': 'oidc', 'display_name': 'Example'},
      'setup_connect_origin': 'https://example.invalid',
      'setup_mobile_supported': true,
    });
    expect(status.oidcSetup, isTrue);
    expect(status.setupMobileSupported, isTrue);
    final ready = ServerStatus.afterSetup(status);
    expect(ready.protocolVersion, appProtocolVersion);
    expect(ready.oidcName, 'Example');
    expect(ready.oidcSetup, isFalse);
    expect(ready.setupMobileSupported, isFalse);
    expect(ready.setupConnectOrigin, isNull);
  });

  for (final version in [
    null,
    false,
    '$appProtocolVersion',
    appProtocolVersion - 1,
    appProtocolVersion + 1,
  ]) {
    test('rejects absent or incompatible protocol $version before parsing payload', () async {
      var successes = 0;
      var requests = 0;
      final api = CoreApi(
        config,
        onSuccess: () => successes++,
        client: MockClient((request) async {
          requests++;
          return http.Response(jsonEncode({'protocol_version': ?version}), 200);
        }),
      );
      await expectLater(
        api.status(),
        throwsA(
          isA<ApiException>()
              .having((e) => e.code, 'code', 'protocol_mismatch')
              .having((e) => e.message, 'reason', currentMessages.coreProtocolMismatch),
        ),
      );
      expect(successes, 0);
      expect(requests, 1);
    });
  }
}
