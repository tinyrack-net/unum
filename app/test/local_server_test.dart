import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/device/local_server.dart';
import 'package:unum_app/src/core_client.dart' show CoreConfig, ResourceVersionWire;

void main() {
  test('browser server accepts only a CDP HTTP origin with port', () {
    expect(LocalServer.validBrowser(''), isTrue);
    expect(LocalServer.validBrowser('http://localhost:9222'), isTrue);
    for (final bad in [
      'https://localhost:9222',
      'http://localhost:9222/path',
      'http://u:p@localhost:9222',
      'http://localhost',
      'file:///tmp',
    ]) {
      expect(LocalServer.validBrowser(bad), isFalse);
    }
  });
  final exe = Platform.environment['UNUM_TEST_SERVER'];
  test('setup check needs no provider; skip survives restart and first provider becomes default', () async {
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('unum-skip-');
    addTearDown(() => tmp.delete(recursive: true));
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final server = LocalServer(executable: exe, directory: tmp, port: socket.port);
    await socket.close();
    addTearDown(server.stop);
    await server.start();
    final code = server.setupCode!;
    Future<http.Response> post(String path, Map<String, dynamic> body, [String? token]) => http.post(
      Uri.parse('${server.url}/api/$path'),
      headers: {'content-type': 'application/json', if (token != null) 'authorization': 'Bearer $token'},
      body: jsonEncode(body),
    );
    expect((await post('setup/check', {'setup_code': 'bad'})).statusCode, 403);
    expect((await post('setup/check', {'setup_code': code})).statusCode, 200);
    final setup = await post('setup', {
      'setup_code': code,
      'password': 'test-only-password',
      'device_name': 'test',
    });
    expect(setup.statusCode, 200);
    final token = jsonDecode(setup.body)['token'] as String;
    Future<Map<String, dynamic>> firstFrame() async {
      final config = CoreConfig(baseUrl: server.url, token: token);
      final ws = await WebSocket.connect(config.activityStream().toString());
      try {
        return jsonDecode(await ws.first.timeout(const Duration(seconds: 5)) as String)
            as Map<String, dynamic>;
      } finally {
        await ws.close();
      }
    }

    final snapshot = await firstFrame();
    String checkSnapshot(Map<String, dynamic> frame) {
      expect(frame['type'], 'snapshot');
      expect(frame['activities'], isEmpty);
      final resources = ResourceVersionWire.decode(frame['resources'] as Map<String, dynamic>);
      expect(resources.instanceId, isNotEmpty);
      expect(resources.collections, contains('notes'));
      return resources.instanceId;
    }

    final instance = checkSnapshot(snapshot);
    expect(await firstFrame(), snapshot);
    await server.stop();
    await server.start();
    expect(server.setupCode, isNull);
    expect(checkSnapshot(await firstFrame()), isNot(instance));
    final empty = await http.get(
      Uri.parse('${server.url}/api/settings/providers'),
      headers: {'authorization': 'Bearer $token'},
    );
    expect(jsonDecode(empty.body)['providers'], isEmpty);
    expect(jsonDecode(empty.body)['default_id'], isNull);
    final saved = await post('settings/providers', {
      'name': 'Mock',
      'preset': 'custom',
      'model': 'test',
      'base_url': 'http://127.0.0.1:1/v1',
    }, token);
    expect(saved.statusCode, 200);
    final data = jsonDecode(saved.body);
    expect(data['default_id'], data['providers'].single['id']);
  }, skip: exe == null);

  test('desktop child owns its port, storage and setup; EOF stops it', () async {
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('unum-child-');
    addTearDown(() => tmp.delete(recursive: true));
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = socket.port;
    final server = LocalServer(executable: exe, directory: tmp, port: port);
    addTearDown(server.stop);
    try {
      await expectLater(server.start(), throwsStateError);
    } finally {
      await socket.close();
    }
    await server.start();
    expect(server.shared, isFalse);
    expect(server.browser, isEmpty);
    expect(server.setupCode, isNotEmpty);
    final url = server.url;
    final other = LocalServer(executable: exe, directory: tmp, port: 0);
    addTearDown(other.stop);
    await expectLater(other.start(), throwsStateError);
    final result = await http.post(
      Uri.parse('$url/api/setup'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'setup_code': server.setupCode,
        'password': 'test-only-password',
        'device_name': 'test',
        'provider': {
          'name': 'Mock',
          'preset': 'custom',
          'model': 'test',
          'base_url': 'http://127.0.0.1:1/v1',
        },
      }),
    );
    expect(result.statusCode, 200);
    await server.configure(false, 'http://127.0.0.1:9222');
    expect(server.setupCode, isNull);
    await server.stop();
    expect(server.running, isFalse);
    await server.start();
    expect(server.browser, 'http://127.0.0.1:9222');
    expect(jsonDecode((await http.get(Uri.parse('$url/api/status'))).body)['configured'], isTrue);
  }, skip: exe == null);
}
