import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings.dart';

const _url = 'https://direct.example.test';
const _token = 'mock-session';
const _email = 'user@example.test';

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

class _Backend implements LocalBackend {
  bool expired = false;
  final requests = <http.Request>[];

  @override
  late final http.Client client = MockClient((request) async {
    requests.add(request);
    return switch (request.url.path) {
      '/api/status' => _json({
        'name': 'Unum',
        'version': '1.0.0',
        'configured': true,
        'auth': {'mode': 'password'},
        'protocol_version': appProtocolVersion,
        'llm_defaults': {'base_url': '', 'model': '', 'has_key': false, 'presets': []},
      }),
      '/api/auth/login' => _json({'token': _token}),
      '/api/me' when expired => _json({'error': 'session expired; sign in again'}, 401),
      '/api/me' => _json({
        'id': 'account-1',
        'email': _email,
        'display_name': 'Test',
        'role': 'user',
        'status': 'active',
      }),
      '/api/projects' || '/api/conversations/page' => _json({'items': []}),
      _ => fail('Unexpected request: ${request.url}'),
    };
  });

  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => fail('Unexpected chat connection');
}

// Keep real SettingsStore serialization; only reattach the in-memory transport on boot.
class _Store extends SettingsStore {
  _Store(this.backend);
  final _Backend backend;

  @override
  Future<CoreConfig?> load() async {
    final saved = await super.load();
    if (saved == null) return null;
    return CoreConfig(baseUrl: saved.baseUrl, token: saved.token, backend: backend);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Backend backend;

  AppSession session() {
    final app = AppSession.demo(store: _Store(backend));
    addTearDown(app.dispose);
    return app;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Unum',
      packageName: 'unum',
      version: '1',
      buildNumber: '1',
      buildSignature: '',
    );
    backend = _Backend();
    final app = session();
    await app.open(CoreConfig(baseUrl: _url, backend: backend));
    expect(app.stage, AppStage.login);
    final token = await app.api.login(email: _email, password: 'test-only', deviceName: 'test-device');
    await app.signedIn(token);
    expect(app.stage, AppStage.ready);
    expect(app.accountId, 'account-1');
    await app.refreshConversations();
    final login = backend.requests.singleWhere((r) => r.url.path == '/api/auth/login');
    expect(login.method, 'POST');
    expect(login.url.origin, _url);
    expect(login.headers['authorization'], isNull);
    expect(jsonDecode(login.body), {'email': _email, 'password': 'test-only', 'device_name': 'test-device'});
    final saved = (await SettingsStore().load())!;
    expect((saved.baseUrl, saved.token), (_url, _token));
    backend.requests.clear();
  });

  test('former host settings never restore a login, even at the same address', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('core.local', true);
    final restored = session();
    await restored.boot();
    expect(restored.stage, AppStage.connect);
    expect(backend.requests, isEmpty);
    final store = SettingsStore();
    await store.save(const CoreConfig(baseUrl: _url));
    final direct = await store.load();
    expect(direct!.baseUrl, _url);
    expect(direct.token, isNull);
    expect(prefs.containsKey('core.local'), isFalse);
  });

  test('direct URL login survives restart without resubmitting credentials', () async {
    final restored = session();
    await restored.boot();
    expect(restored.stage, AppStage.ready);
    expect(restored.accountId, 'account-1');
    expect(restored.config!.token, _token);
    await restored.refreshConversations();
    final me = backend.requests.singleWhere((r) => r.url.path == '/api/me');
    expect(me.url.toString(), '$_url/api/me');
    expect(me.headers['authorization'], 'Bearer $_token');
    expect(backend.requests.any((r) => r.url.path == '/api/auth/login'), isFalse);
  });

  test('expired direct session keeps the URL but clears the token before another boot', () async {
    backend.expired = true;
    final expired = session();
    await expired.boot();
    expect(expired.stage, AppStage.login);
    expect(expired.accountId, isNull);
    expect(expired.config!.token, isNull);
    expect(expired.recovery.active, isFalse);
    expect(backend.requests.map((r) => r.url.path), ['/api/status', '/api/me']);
    expect(backend.requests.last.headers['authorization'], 'Bearer $_token');
    final saved = (await SettingsStore().load())!;
    expect((saved.baseUrl, saved.token), (_url, null));

    backend.requests.clear();
    final restarted = session();
    await restarted.boot();
    expect(restarted.stage, AppStage.login);
    expect(backend.requests.single.url.toString(), '$_url/api/status');
    expect(backend.requests.single.headers['authorization'], isNull);
  });
}
