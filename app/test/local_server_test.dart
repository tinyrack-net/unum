import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/device/local_server.dart';
import 'package:unum_app/src/core_client.dart' show CoreConfig, ResourceVersionWire;

void main() {
  test('browser server accepts only a CDP HTTP origin with port', () {
    expect(LocalServer.validBrowser(''), isFalse);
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
  test('only the fixed browser beside the server is eligible', () async {
    final dir = await Directory.systemTemp.createTemp('unum-bundle-');
    addTearDown(() => dir.delete(recursive: true));
    final server = LocalServer(executable: '${dir.path}/MacOS/unum-server');
    expect(server.browserBundled, isFalse);
    final root = await Directory('${dir.path}/MacOS/browser').create(recursive: true);
    if (Platform.isWindows) {
      await File('${root.path}/bootstrap.exe').create();
      expect(server.browserBundled, isFalse);
      await File('${root.path}/unum_browser.dll').create();
    } else {
      final helper = await File(
        Platform.isMacOS
            ? '${dir.path}/Helpers/Unum Browser.app/Contents/MacOS/Unum Browser'
            : '${root.path}/unum-browser',
      ).create(recursive: true);
      expect(server.browserBundled, isFalse);
      await Process.run('chmod', ['+x', helper.path]);
    }
    expect(server.browserBundled, isTrue);
  });

  test('legacy URL migration, explicit child arguments and no missing-bundle fallback', () async {
    const key = 'desktop.server.options';
    const url = 'http://localhost:9222';
    SharedPreferences.setMockInitialValues({
      key: jsonEncode({'browser': ''}),
    });
    final dir = await Directory.systemTemp.createTemp('unum-modes-');
    addTearDown(() => dir.delete(recursive: true));
    final child = await (await File('${dir.path}/MacOS/unum-server').create(recursive: true))
        .writeAsString(r"""#!/bin/sh
printf '%s\n' "$@" > args
echo 'UNUM_READY -'
cat >/dev/null
""");
    final helper = await File(
      Platform.isMacOS
          ? '${dir.path}/Helpers/Unum Browser.app/Contents/MacOS/Unum Browser'
          : '${dir.path}/MacOS/browser/unum-browser',
    ).create(recursive: true);
    await Process.run('chmod', ['+x', child.path, helper.path]);
    final server = LocalServer(executable: child.path, directory: dir);
    addTearDown(server.stop);
    void check(BrowserBackend mode) {
      final args = File('${dir.path}/args').readAsLinesSync();
      expect(args.skipWhile((arg) => arg != '--browser-backend'), [
        '--browser-backend',
        mode.name,
        if (mode == BrowserBackend.cdp) ...['--browser-cdp-url', url],
      ]);
      expect(server.backend, mode);
    }

    await server.start();
    check(BrowserBackend.disabled);
    await server.stop();
    SharedPreferences.setMockInitialValues({
      key: jsonEncode({'browser': url}),
    });
    await server.start();
    check(BrowserBackend.cdp);
    await expectLater(server.configure(false, BrowserBackend.cdp, ''), throwsFormatException);
    expect(server.running, isTrue);
    await server.configure(false, BrowserBackend.disabled, url);
    await server.stop();
    await server.start();
    check(BrowserBackend.disabled);
    expect(server.browser, url);
    await server.configure(false, BrowserBackend.embedded, url);
    check(BrowserBackend.embedded);
    await server.stop();
    await helper.delete();
    await server.start();
    check(BrowserBackend.embedded);
    expect(server.browserBundled, isFalse);
  }, skip: Platform.isWindows);

  final exe = Platform.environment['UNUM_TEST_SERVER'];
  test('bundled desktop server persists opt-in and can disable the browser', () async {
    final path = Platform.environment['UNUM_TEST_CEF_SERVER']!;
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('unum-embedded-');
    addTearDown(() => tmp.delete(recursive: true));
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final server = LocalServer(executable: path, directory: tmp, port: socket.port);
    await socket.close();
    addTearDown(server.stop);
    expect(server.browserBundled, isTrue);
    await server.start();
    expect(server.backend, BrowserBackend.disabled);
    await server.configure(false, BrowserBackend.embedded, '');
    await server.stop();
    await server.start();
    expect(server.backend, BrowserBackend.embedded);
    expect(server.shared, isFalse);
    expect((await http.get(Uri.parse('${server.url}/healthz'))).body, 'ok');
    await server.configure(false, BrowserBackend.disabled, '');
    expect(server.backend, BrowserBackend.disabled);
    expect(server.running, isTrue);
  }, skip: !Platform.environment.containsKey('UNUM_TEST_CEF_SERVER'));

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
      'email': 'admin@localhost.invalid',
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
    expect(jsonDecode(empty.body), isNot(contains('default_model')));
    final listing = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listing.close);
    listing.listen((request) {
      request.response
        ..statusCode = 404
        ..close();
    });
    final checked = await post('llm/connections/check', {
      'connection': {'kind': 'preset', 'preset': 'ollama', 'base_url': 'http://127.0.0.1:${listing.port}/v1'},
    }, token);
    expect(checked.statusCode, 200, reason: checked.body);
    expect(jsonDecode(checked.body)['listing'], 'unsupported');
    final saved = await post('settings/providers', {
      'draft_id': jsonDecode(checked.body)['draft_id'],
      'default_model': 'test',
    }, token);
    expect(saved.statusCode, 200, reason: saved.body);
    final data = jsonDecode(saved.body);
    expect(data['default_model'], {'provider': data['providers'].single['id'], 'model': 'test'});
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
        'email': 'demo@example.test',
        'password': 'test-only-password',
        'device_name': 'test',
      }),
    );
    expect(result.statusCode, 200);
    await server.configure(false, BrowserBackend.cdp, 'http://127.0.0.1:9222');
    expect(server.setupCode, isNull);
    await server.stop();
    expect(server.running, isFalse);
    await server.start();
    expect(server.browser, 'http://127.0.0.1:9222');
    expect(jsonDecode((await http.get(Uri.parse('$url/api/status'))).body)['configured'], isTrue);
  }, skip: exe == null);
}
