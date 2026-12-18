import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/device/local_server.dart';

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
