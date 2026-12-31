import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unum_app/src/core_client.dart';

const _config = CoreConfig(baseUrl: 'https://core.invalid/', token: 'mock-session');
const _id = '8890b93f-98cb-4127-b7cb-80ae94b96575';
const _fingerprint = 'AbC-_0123456789012345678901234567890123456A';

void main() {
  test('per-device edits cannot enable permissions or change the target', () async {
    final bodies = <Object?>[];
    final api = CoreApi(
      _config,
      client: MockClient((r) async {
        expect(r.method, 'PATCH');
        expect(r.url.path, '/api/connect/devices/$_id');
        expect(r.followRedirects, isFalse);
        bodies.add(jsonDecode(utf8.decode(r.bodyBytes)));
        return http.Response('', 204);
      }),
    );
    await api.renameConnectDevice(_id, ' 내 휴대폰 ');
    await api.disableConnectPermission(_id, push: true);
    await api.disableConnectPermission(_id, push: false);
    await expectLater(api.renameConnectDevice(_id, 'x\u202ey'), throwsFormatException);
    await expectLater(api.disableConnectPermission('../', push: false), throwsFormatException);
    expect(bodies, [
      {'name': '내 휴대폰'},
      {'push': false},
      {'remote': false},
    ]);
  });
  test('issue accepts only the requested permissions and matching invitation', () async {
    final expiry = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 300;
    final link = ConnectInvite.fromJson({
      'v': 1,
      'server_id': 'ed252d17-7028-4905-ada7-f0883a2d9b52',
      'invite_id': _id,
      'secret': base64Url.encode(List<int>.generate(32, (i) => i)).replaceAll('=', ''),
      'fingerprint': _fingerprint,
      'expires_at': expiry,
      'relay_url': 'https://relay.invalid',
      'remote': true,
      'push': false,
    }).toLink();
    final api = CoreApi(
      _config,
      client: MockClient((r) async {
        expect(r.url.path, '/api/connect/invites');
        expect(r.method, 'POST');
        expect(r.followRedirects, isFalse);
        expect(jsonDecode(r.body)['remote'], isTrue);
        return http.Response(jsonEncode({'link': link, 'expires_at': expiry, 'id': _id}), 201);
      }),
    );
    expect((await api.issueConnectInvite(push: false, remote: true)).id, _id);
    await expectLater(api.issueConnectInvite(push: true, remote: true), throwsA(isA<ApiException>()));
  });

  test('Connect management uses bearer auth and only sends the reviewed fingerprint', () async {
    final requests = <http.Request>[];
    final api = CoreApi(
      _config,
      client: MockClient((request) async {
        requests.add(request);
        if (request.method != 'GET') return http.Response('', 204);
        final device = {
          'id': _id,
          'push': true,
          'remote': false,
          'name': 'Phone',
          'fingerprint': _fingerprint,
        };
        if (request.url.path.endsWith('/devices')) {
          return http.Response(
            jsonEncode([
              {...device, 'current': true},
            ]),
            200,
          );
        }
        return http.Response(jsonEncode({...device, 'expires_at': 1900000000, 'approved': false}), 200);
      }),
    );
    final device = (await api.connectDevices()).single;
    expect(device.current && device.push && !device.remote, isTrue);
    await api.revokeConnectDevice(device.id);
    final status = await api.connectInviteStatus(_id);
    expect(status.name, 'Phone');
    expect(status.expiresAt, 1900000000);
    expect(status.approved, isFalse);
    await api.approveConnectInvite(status.id, fingerprint: status.fingerprint!);
    await api.cancelConnectInvite(status.id);

    const base = 'https://core.invalid/api/connect';
    expect(requests.map((r) => '${r.method} ${r.url}'), [
      'GET $base/devices',
      'DELETE $base/devices/$_id',
      'GET $base/invites/$_id',
      'POST $base/invites/$_id/approve',
      'DELETE $base/invites/$_id',
    ]);
    for (final request in requests) {
      expect(request.headers['authorization'], 'Bearer ${_config.token}');
      if (request.method == 'POST') {
        expect(request.headers['content-type'], startsWith('application/json'));
        expect(jsonDecode(request.body), {'fingerprint': _fingerprint});
      } else {
        expect(request.body, isEmpty);
      }
    }
  });

  test('pending invites have no claimant; links are rejected before transport', () async {
    var calls = 0;
    final api = CoreApi(
      _config,
      client: MockClient((_) async {
        calls++;
        return http.Response(
          jsonEncode({'id': _id, 'expires_at': 1900000000, 'push': false, 'remote': true, 'approved': false}),
          200,
        );
      }),
    );
    final pending = await api.connectInviteStatus(_id);
    expect(pending.name, isNull);
    expect(pending.fingerprint, isNull);
    await expectLater(
      api.cancelConnectInvite('unum://connect/v1#mock-secret'),
      throwsA(isA<FormatException>().having((e) => e.toString(), 'message', isNot(contains('mock-secret')))),
    );
    expect(calls, 1);
  });

  test('HTTP and transport errors cannot echo secrets to callers or observers', () async {
    const echo = 'mock-session mock-secret';
    final failures = <ApiException>[];
    var calls = 0;
    final api = CoreApi(
      _config,
      onFailure: failures.add,
      client: MockClient((_) async {
        if (++calls == 1) return http.Response(jsonEncode({'error': echo, 'code': echo}), 401);
        throw http.ClientException(echo);
      }),
    );
    for (final status in [401, 0]) {
      await expectLater(
        api.connectInviteStatus(_id),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', status)),
      );
    }
    expect(failures, hasLength(2));
    for (final failure in failures) {
      expect(failure.code, isNull);
      expect(failure.toString(), isNot(contains('mock-')));
    }
  });
}
