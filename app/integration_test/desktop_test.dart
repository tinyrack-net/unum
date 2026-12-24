// Desktop app against a real stack: This device settings, the bundled envd
// as "this computer", the tray feature and the device connection.
//
//   scripts/test.sh desktop-linux      (Linux, under Xvfb)
//   python scripts/verify.py test desktop-windows (Windows)
//
// The server must be fresh; UNUM_TEST_BASE and UNUM_TEST_ROOT come from the
// runner (--dart-define).
import 'dart:convert';
import 'dart:io';

import 'package:tinyrack_ui/tinyrack_ui.dart' show TRNavigationPane, TRSwitch;

import 'package:unum_app/main.dart';
import 'package:unum_app/src/core_client.dart' show PutLlmProvider;
import 'package:unum_app/src/settings.dart' show defaultDeviceName;
import 'package:unum_app/src/device/this_computer.dart';
import 'package:unum_app/src/device/wsl_discovery.dart';
import 'package:unum_app/src/device/local_server.dart';
import 'package:flutter/widgets.dart' show EditableText, Scrollable;
import 'package:unum_app/src/session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'resource_sync.dart';
import 'page_turns.dart';
import 'pod_native.dart';
import 'desktop_capture.dart';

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

Future<Map<String, dynamic>> _patch(String path, String token, Object body) async {
  final r = await http.patch(
    Uri.parse('$base$path'),
    headers: {'authorization': 'Bearer $token', 'content-type': 'application/json'},
    body: jsonEncode(body),
  );
  expect(r.statusCode, 200, reason: r.body);
  return jsonDecode(r.body) as Map<String, dynamic>;
}

Future<void> _until(WidgetTester t, bool Function() ok, {int seconds = 20}) async {
  for (var i = 0; i < seconds * 10; i++) {
    if (ok()) return;
    await t.pump(const Duration(milliseconds: 100));
    await Future<void>.delayed(const Duration(milliseconds: 0));
  }
}

const _guestName = 'unum_test';
bool get _guestTest => Platform.isWindows && Platform.environment['UNUM_TEST_WSL_GUEST'] == _guestName;

void _isolate(AppSession session) {
  final computer = session.device.computer!;
  computer.mcpDirectoryForTest = Directory('$root/mcp');
  computer.discoverForTest = () async {
    if (!_guestTest) return const [];
    return (await WslDistribution.discover()).where((d) => d.name == _guestName).toList();
  };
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

  testWidgets('Desktop chat page turns and session restoration', pageTurns);
  testWidgets('this device: this computer runs envd, the agent reads a file', (t) async {
    expect(base, isNotEmpty, reason: 'UNUM_TEST_BASE is required');
    final status = jsonDecode((await http.get(Uri.parse('$base/api/status'))).body) as Map<String, dynamic>;
    final defaults = status['llm_defaults'] as Map<String, dynamic>;
    final token =
        (await _post('/api/setup', {
              'email': 'admin@example.test',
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
    await checkNativePod(t, base, token);
    SharedPreferences.setMockInitialValues({'core.url': base, 'core.token': token});
    Directory(root).createSync(recursive: true);
    File('$root/note.txt').writeAsStringSync('desktop-marker-42\n');

    final session = AppSession();
    _isolate(session);
    // Whatever happens, do not leave envd running.
    addTearDown(() => session.device.computer?.stop());
    await t.pumpWidget(UnumApp(session: session..boot()));
    await _until(t, () => session.stage == AppStage.ready);
    await t.pumpAndSettle();
    final computer = session.device.computer!;
    expect(computer.enabled, isFalse);

    // The device connection comes up with the tray feature on by default
    // (no capabilities are tools on desktop yet).
    await _until(t, () => session.device.link.online);
    expect(session.device.link.online, isTrue, reason: 'device socket online');
    final online = await _get('/api/devices', token) as List;
    expect(online.map((d) => (d as Map)['name']), contains('Test PC'));

    await checkResourceSync(t, session, base, token);
    // Settings → This device.
    await t.tap(find.text('Settings'));
    await t.pumpAndSettle();
    await t.scrollUntilVisible(
      find.text('This device'),
      240,
      scrollable: find.descendant(of: find.byType(TRNavigationPane), matching: find.byType(Scrollable)).first,
    );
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

    for (final label in ['Keep running in the tray', 'Start when I sign in', 'Use this computer']) {
      expect(find.byWidgetPredicate((w) => w is TRSwitch && w.semanticLabel == label), findsOneWidget);
    }
    await checkDesktopCapture(t, base, token);
    expect(find.text('Add folder'), findsNothing);
    final toggle = find.byWidgetPredicate((w) => w is TRSwitch && w.semanticLabel == 'Use this computer');
    await t.ensureVisible(toggle);
    await t.pumpAndSettle();
    await t.tap(toggle.hitTestable());
    await _until(t, () => computer.name != null);
    final name = computer.name!;
    await _until(t, () => computer.state == EnvdState.running, seconds: 30);
    expect(computer.state, EnvdState.running, reason: computer.log.join('\n'));

    final envs = await _get('/api/envs', token) as List;
    final env = envs.cast<Map>().firstWhere((e) => e['name'] == name);
    expect(env['state'], 'connected');
    expect(env.containsKey('mode') || env.containsKey('roots'), isFalse);
    if (Platform.isLinux) {
      // The settings live with envd. Any client edits them through the server.
      expect(find.text('MCP services on this computer'), findsOneWidget);
      const script = '''
import sys, json
for line in sys.stdin:
    req=json.loads(line)
    if 'id' not in req: continue
    if req['method']=='initialize': result=dict(protocolVersion='2025-11-25',capabilities={'tools':{}},serverInfo=dict(name='fixture',version='1'))
    else: result=dict(tools=[dict(name='demo_tool',inputSchema=dict(type='object'))])
    print(json.dumps(dict(jsonrpc='2.0',id=req['id'],result=result)),flush=True)
''';
      final saved = await _patch('/api/envs/$name/mcp', token, {
        'set': {
          'desktop-fixture': {
            'command': 'python3',
            'args': ['-c', script],
          },
        },
      });
      expect((saved['status'] as List).single, containsPair('tools', 1));
      final services = find.text('MCP services on this computer');
      await t.ensureVisible(services);
      await t.pumpAndSettle();
      await t.tap(services.hitTestable());
      await _until(t, () => find.text('desktop-fixture').evaluate().isNotEmpty, seconds: 6);
      await t.pumpAndSettle();
      final fixture = find.text('desktop-fixture');
      await t.ensureVisible(fixture);
      await t.pumpAndSettle();
      await t.tap(fixture.hitTestable());
      await t.pumpAndSettle();
      expect(find.text('demo_tool'), findsOneWidget);
      final removed = await _patch('/api/envs/$name/mcp', token, {
        'remove': ['desktop-fixture'],
      });
      expect(removed['servers'], isEmpty);
      expect(computer.state, EnvdState.running);
      await t.tap(find.text('This device').first);
      await t.pumpAndSettle();
    }
    String? runningGuest;
    if (_guestTest) {
      // Explicitly selected, already running disposable guest only.
      final result = await Process.run('wsl.exe', ['--list', '--running', '--quiet'], stdoutEncoding: null);
      expect(result.exitCode, 0);
      final bytes = result.stdout as List<int>;
      final running = const LineSplitter().convert(
        String.fromCharCodes([for (var i = 0; i + 1 < bytes.length; i += 2) bytes[i] | bytes[i + 1] << 8]),
      );
      expect(running, contains(_guestName), reason: 'Start the dedicated test guest first');
      await computer.refreshWsl();
      await _until(
        t,
        () => computer.distributions.every((d) => computer.wslState(d.id) == EnvdState.running),
      );
      expect(computer.discoveryError, isNull);
      expect(computer.distributions.map((d) => d.name), [_guestName]);
      for (final d in computer.distributions) {
        expect(computer.wslEnabled(d.id), isTrue);
        final guest = (await session.api.envs()).singleWhere(
          (e) => e.wsl?.parentEnv == name && e.wsl?.distribution == d.name,
        );
        expect(guest.os, 'linux');
        expect(guest.home, isNull);
        expect(guest.displayName, contains('WSL: ${d.name}'));
        final switchFinder = find.byWidgetPredicate((w) => w is TRSwitch && w.semanticLabel == d.name);
        await t.pumpAndSettle();
        await t.ensureVisible(switchFinder);
        await t.pumpAndSettle();
        await t.tap(switchFinder);
        await _until(t, () => computer.wslState(d.id) == EnvdState.off);
        expect(computer.wslState(d.id), EnvdState.off);
        expect(computer.state, EnvdState.running);
        await t.pumpAndSettle();
        await t.tap(switchFinder);
        await _until(t, () => computer.wslState(d.id) == EnvdState.running);
        expect(computer.wslState(d.id), EnvdState.running);
        expect(
          (await session.api.envs())
              .singleWhere((e) => e.wsl?.parentEnv == name && e.wsl?.distribution == d.name)
              .name,
          guest.name,
        );
        stdout.writeln('ok   WSL ${d.name}: paired and toggled');
        if (running.contains(d.name) && runningGuest == null) {
          final home = await session.api.envHome(guest.name);
          expect(home, startsWith('/'));
          await session.api.envDirs(guest.name, home);
          expect(await session.api.envDirs(guest.name, '/'), contains('etc'));
          runningGuest = guest.name;
          stdout.writeln('ok   WSL ${d.name}: home and folder browsing');
          // The guest keeps its own MCP file. A command is tested inside WSL;
          // a URL is refused there, and nothing is written for a failure.
          final mcp = '/api/envs/${guest.name}/mcp';
          final added = await _patch(mcp, token, {
            'set': {
              'desktop-wsl-fixture': {
                'command': 'sh',
                'args': [
                  '-c',
                  r'''while read -r l; do id=$(printf %s "$l" | sed -n 's/.*"id":\([0-9]*\).*/\1/p'); [ -z "$id" ] && continue; case "$l" in *initialize*) r='{"protocolVersion":"2025-11-25","capabilities":{"tools":{}},"serverInfo":{"name":"w","version":"1"}}';; *) r='{"tools":[{"name":"wsl_tool","inputSchema":{"type":"object"}}]}';; esac; printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$r"; done''',
                ],
              },
            },
          });
          expect(
            (added['status'] as List).cast<Map>().singleWhere((s) => s['name'] == 'desktop-wsl-fixture'),
            containsPair('tools', 1),
          );
          final url = await http.patch(
            Uri.parse('$base$mcp'),
            headers: {'authorization': 'Bearer $token', 'content-type': 'application/json'},
            body: jsonEncode({
              'set': {
                'desktop-wsl-url': {'url': 'http://localhost:1/mcp'},
              },
            }),
          );
          expect(url.statusCode, 400, reason: url.body);
          final removed = await _patch(mcp, token, {
            'remove': ['desktop-wsl-fixture'],
          });
          expect((removed['servers'] as Map).containsKey('desktop-wsl-fixture'), isFalse);
          stdout.writeln('ok   WSL ${d.name}: MCP add, test and remove');
        }
      }
    } else if (Platform.isWindows) {
      expect(computer.distributions, isEmpty);
      stdout.writeln('Not run: optional dedicated WSL guest');
    }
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
    final readCommand = Platform.isWindows ? 'Get-Content note.txt' : 'cat note.txt';
    final shellCall = runningGuest == null
        ? ''
        : '@call env_exec ${jsonEncode({'env': runningGuest, 'cmd': 'uname -s'})} ';
    ws.add(
      jsonEncode({
        'type': 'user_message',
        // jsonEncode: Windows paths have backslashes.
        'text':
            '@call env_exec ${jsonEncode({'env': name, 'cwd': root, 'cmd': readCommand})} '
            '$shellCall@say {{out:0}} ${runningGuest == null ? '' : '{{out:1}}'}',
      }),
    );
    final text = StringBuffer();
    final events = <String>[];
    await for (final m in ws) {
      final ev = jsonDecode(m as String) as Map<String, dynamic>;
      events.add(ev['type'] as String);
      if (ev['type'] == 'request') {
        final request = ev['request'] as Map;
        expect(request['tool'], 'env_exec');
        final args = request['arguments'] as Map;
        if (args['env'] == name) {
          expect(args['cwd'], root);
          expect(args['cmd'], readCommand);
        } else {
          expect(runningGuest, isNotNull);
          expect(args['env'], runningGuest);
          expect(args['cmd'], 'uname -s');
        }
        ws.add(
          jsonEncode({
            'type': 'respond',
            'request': ev['id'],
            'response': {'type': 'approve'},
          }),
        );
      }
      if (ev['type'] == 'assistant_delta') text.write(ev['text']);
      if (ev['type'] == 'error') text.write('error: ${ev['message']}');
      if (ev['type'] == 'turn_done') break;
    }
    await ws.close();
    expect(text.toString(), contains('desktop-marker-42'), reason: 'events: $events');
    if (runningGuest != null) {
      expect(text.toString(), contains('Linux'));
      stdout.writeln('ok   WSL agent shell: Linux');
    }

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
    _isolate(session);
    await t.pumpWidget(UnumApp(session: session..boot()));
    await _until(t, () => session.stage == AppStage.connect);
    await t.pumpAndSettle();
    await t.tap(find.text('Run a server on this computer'));
    await _until(t, () => session.stage == AppStage.setup);
    await t.pumpAndSettle();
    expect(find.text('Create an administrator account'), findsOneWidget);
    expect(server.shared, isFalse);
    expect(server.backend, BrowserBackend.disabled);
    expect(server.browser, isEmpty);
    expect(session.device.computer!.enabled, isFalse);
    await t.enterText(find.byType(EditableText).first, 'admin@example.test');
    for (final f in [find.byType(EditableText).at(1), find.byType(EditableText).last]) {
      await t.enterText(f, 'desktop-test-only');
    }
    for (final label in ['Continue', 'Finish setup']) {
      await t.ensureVisible(find.text(label));
      await t.pumpAndSettle();
      await t.tap(find.text(label));
      await t.pumpAndSettle();
    }
    await _until(t, () => session.stage == AppStage.ready);
    expect(session.stage, AppStage.ready);
    expect(session.device.computer!.state, EnvdState.off);
    await _until(t, () => session.device.link.online);
    await t.pumpAndSettle();
    await t.tap(find.text('Settings'));
    await t.pumpAndSettle();
    await t.scrollUntilVisible(
      find.text('This device'),
      240,
      scrollable: find.descendant(of: find.byType(TRNavigationPane), matching: find.byType(Scrollable)).first,
    );
    await t.pumpAndSettle();
    await t.tap(find.text('This device').first);
    await t.pumpAndSettle();
    expect(find.text('Use this computer'), findsWidgets);
    expect(find.text('Capsule screenshots'), findsNothing);
    final mockPort = int.tryParse(Platform.environment['MOCK_LLM_PORT'] ?? '');
    if (mockPort != null) {
      final providers = await session.api.saveProvider(
        PutLlmProvider(
          name: 'Local mock',
          preset: 'bifrost',
          model: 'mock-model',
          baseUrl: 'http://127.0.0.1:$mockPort/v1',
          apiKey: 'mock',
        ),
      );
      await session.api.setDefaultModel(
        providers.providers.singleWhere((p) => p.name == 'Local mock').id,
        'mock-model',
      );
      await checkDesktopCapture(t, server.url, session.config!.token!, hostName: defaultDeviceName());
      expect(session.device.computer!.enabled, isFalse);
      expect(server.shared, isFalse);
    }
    await session.configureServer(false, BrowserBackend.cdp, 'http://127.0.0.1:9222');
    await t.pumpAndSettle();
    expect(session.stage, AppStage.ready);
    expect(server.backend, BrowserBackend.cdp);
    expect(server.browser, 'http://127.0.0.1:9222');
    await session.changeServer();
    expect(server.running, isFalse);
    await t.pumpAndSettle();
  });
}
