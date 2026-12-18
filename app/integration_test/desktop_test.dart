// Desktop app against a real stack: This device settings, the bundled envd
// as "this computer", the tray feature and the device connection.
//
//   scripts/test.sh desktop-linux      (Linux, under Xvfb)
//   scripts/desktop-windows.ps1        (Windows)
//
// The server must be fresh; UNUM_TEST_BASE and UNUM_TEST_ROOT come from the
// runner (--dart-define).
import 'dart:convert';
import 'dart:io';

import 'package:tinyrack_ui/tinyrack_ui.dart' show TRSwitch;

import 'package:unum_app/main.dart';
import 'package:unum_app/src/device/this_computer.dart';
import 'package:unum_app/src/device/local_server.dart';
import 'package:flutter/widgets.dart' show EditableText;
import 'package:unum_app/src/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// From --dart-define (flutter test) or the environment (the prebuilt bundle
// run by scripts/test.sh, so stacks share one build).
final base = const String.fromEnvironment('UNUM_TEST_BASE').isNotEmpty
    ? const String.fromEnvironment('UNUM_TEST_BASE')
    : Platform.environment['UNUM_TEST_BASE'] ?? '';
final root = const String.fromEnvironment('UNUM_TEST_ROOT').isNotEmpty
    ? const String.fromEnvironment('UNUM_TEST_ROOT')
    : Platform.environment['UNUM_TEST_ROOT'] ?? '${Directory.systemTemp.path}/unum-desktop-test';

Future<Map<String, dynamic>> _post(String path, Object body, {String? token}) async {
  final r = await http.post(
    Uri.parse('$base$path'),
    headers: {'content-type': 'application/json', 'authorization': ?(token == null ? null : 'Bearer $token')},
    body: jsonEncode(body),
  );
  return r.body.isEmpty ? {} : jsonDecode(r.body) as Map<String, dynamic>;
}

Future<Object?> _get(String path, String token) async {
  final r = await http.get(Uri.parse('$base$path'), headers: {'authorization': 'Bearer $token'});
  return jsonDecode(r.body);
}

Future<void> _until(WidgetTester t, bool Function() ok, {int seconds = 20}) async {
  for (var i = 0; i < seconds * 10; i++) {
    if (ok()) return;
    await t.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 0));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // Run as a plain bundle (no flutter tool attached): exit with the result.
  final binding = IntegrationTestWidgetsFlutterBinding.instance;
  if (Platform.environment['UNUM_TEST_BASE'] != null) {
    tearDownAll(() async {
      // Failures recorded by the binding (an expect that threw).
      final failed = binding.failureMethodsDetails.isNotEmpty;
      stdout.writeln(failed ? 'FAIL desktop test' : 'ok   desktop test');
      await stdout.flush();
      Future<void>.delayed(const Duration(milliseconds: 200), () => exit(failed ? 1 : 0));
    });
  }

  testWidgets('this device: this computer runs envd, the agent reads a file', (t) async {
    expect(base, isNotEmpty, reason: 'UNUM_TEST_BASE is required');
    final status = jsonDecode((await http.get(Uri.parse('$base/api/status'))).body) as Map<String, dynamic>;
    final defaults = status['llm_defaults'] as Map<String, dynamic>;
    final token =
        (await _post('/api/setup', {
              'setup_code': 'DEV-SETUP',
              'password': '00000000',
              'device_name': 'Test PC',
              'use_server_key': true,
              'provider': {
                'name': 'Server',
                'preset': 'bifrost',
                'base_url': defaults['base_url'],
                'model': defaults['model'],
              },
            }))['token']
            as String;
    SharedPreferences.setMockInitialValues({'core.url': base, 'core.token': token});
    Directory(root).createSync(recursive: true);
    File('$root/note.txt').writeAsStringSync('desktop-marker-42\n');

    final session = AppSession();
    // Whatever happens, do not leave envd running.
    addTearDown(() => session.device.computer?.stop());
    await t.pumpWidget(UnumApp(session: session..boot()));
    await _until(t, () => session.stage == AppStage.computer);
    expect(session.stage, AppStage.computer);
    await t.pumpAndSettle();
    final computer = session.device.computer!;
    expect(computer.enabled, isFalse);
    await t.tap(find.byType(TRSwitch));
    await t.pumpAndSettle();
    await t.tap(find.text('Continue'));
    await _until(t, () => session.stage == AppStage.ready);
    expect(session.stage, AppStage.ready);

    // The device connection comes up with the tray feature on by default
    // (no capabilities are tools on desktop yet).
    await _until(t, () => session.device.link.online);
    expect(session.device.link.online, isTrue, reason: 'device socket online');
    final online = await _get('/api/devices', token) as List;
    expect(online.map((d) => (d as Map)['name']), contains('Test PC'));

    // Settings → This device.
    await t.tap(find.text('Settings'));
    await t.pumpAndSettle();
    await t.ensureVisible(find.text('This device').first);
    await t.pumpAndSettle();
    await t.tap(find.text('This device').first);
    await t.pumpAndSettle();
    expect(find.text('Keep running in the tray'), findsOneWidget);
    expect(find.text('Start when I sign in'), findsOneWidget);
    expect(find.text('Use this computer'), findsWidgets);
    expect(
      ThisComputer.bundled,
      isTrue,
      reason: 'envd is bundled next to the app (${ThisComputer.envdPath})',
    );

    expect(find.byType(TRSwitch), findsNWidgets(3));
    expect(find.text('Add folder'), findsNothing);
    final name = computer.name!;
    await _until(t, () => computer.state == EnvdState.running, seconds: 30);
    expect(computer.state, EnvdState.running, reason: computer.log.join('\n'));

    final envs = await _get('/api/envs', token) as List;
    final env = envs.cast<Map>().firstWhere((e) => e['name'] == name);
    expect(env['state'], 'connected');
    expect(env.containsKey('mode') || env.containsKey('roots'), isFalse);
    if (Platform.isWindows) {
      final drives = await session.api.envDirs(name, '');
      expect(drives, contains(Directory(root).absolute.path.substring(0, 3)));
      expect(
        await session.api.envDirs(name, Directory(root).parent.path),
        contains(Directory(root).uri.pathSegments.reversed.firstWhere((s) => s.isNotEmpty)),
      );
    }

    // The agent reads the file through the mock LLM.
    final ws = await WebSocket.connect('${base.replaceFirst('http', 'ws')}/ws?token=$token');
    ws.add(jsonEncode({'type': 'open', 'id': null}));
    ws.add(
      jsonEncode({
        'type': 'user_message',
        // jsonEncode: Windows paths have backslashes.
        'text':
            '@call env_read_file ${jsonEncode({'env': name, 'path': '$root${Platform.pathSeparator}note.txt'})} '
            '@say {{last}}',
      }),
    );
    final text = StringBuffer();
    final events = <String>[];
    await for (final m in ws) {
      final ev = jsonDecode(m as String) as Map<String, dynamic>;
      events.add(ev['type'] as String);
      if (ev['type'] == 'assistant_delta') text.write(ev['text']);
      if (ev['type'] == 'error') text.write('error: ${ev['message']}');
      if (ev['type'] == 'turn_done') break;
    }
    await ws.close();
    expect(text.toString(), contains('desktop-marker-42'), reason: 'events: $events');

    await computer.setEnabled(false);
    expect(computer.state, EnvdState.off);
    await computer.setEnabled(true);
    await _until(t, () => computer.state == EnvdState.running);
    expect(computer.name, name);
    await computer.setEnabled(false);
    await t.pumpAndSettle();
  });

  testWidgets('local server onboarding never opts into the shell or sharing', (t) async {
    SharedPreferences.setMockInitialValues({});
    final tmp = await Directory.systemTemp.createTemp('unum-local-');
    addTearDown(() => tmp.delete(recursive: true));
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final server = LocalServer(directory: tmp, port: socket.port);
    await socket.close();
    expect(server.bundled, isTrue);
    addTearDown(server.stop);
    final session = AppSession(localServer: server);
    await t.pumpWidget(UnumApp(session: session..boot()));
    await _until(t, () => session.stage == AppStage.connect);
    await t.pumpAndSettle();
    await t.tap(find.text('Run a server on this computer'));
    await _until(t, () => session.stage == AppStage.setup);
    await t.pumpAndSettle();
    expect(find.text('Create a password'), findsOneWidget);
    expect(server.shared, isFalse);
    expect(server.browser, isEmpty);
    expect(session.device.computer!.enabled, isFalse);
    for (final f in [find.byType(EditableText).first, find.byType(EditableText).last]) {
      await t.enterText(f, 'desktop-test-only');
    }
    for (final label in ['Continue', 'Continue', 'Finish setup']) {
      await t.tap(find.text(label));
      await t.pumpAndSettle();
    }
    await _until(t, () => session.stage == AppStage.computer);
    expect(session.stage, AppStage.computer);
    await session.chooseComputer(false);
    expect(session.stage, AppStage.ready);
    expect(session.device.computer!.state, EnvdState.off);
    await session.configureServer(false, 'http://127.0.0.1:9222');
    expect(session.stage, AppStage.ready);
    expect(server.browser, 'http://127.0.0.1:9222');
    await session.changeServer();
    expect(server.running, isFalse);
    await t.pumpAndSettle();
  });
}
