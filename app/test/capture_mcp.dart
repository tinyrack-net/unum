import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'capture_fonts.dart';

const error448 = 'The path cannot be traversed because it contains an untrusted mount point. (os error 448)';

class _Failure implements LocalBackend {
  _Failure(this.demo);
  final LocalBackend demo;
  bool triggered = false;
  @override
  late final client = MockClient((req) async {
    if (req.method == 'PATCH' && req.url.path.endsWith('/mcp')) {
      triggered = true;
      return http.Response(jsonEncode({'error': 'missing-server: $error448'}), 400);
    }
    final copy = http.Request(req.method, req.url)
      ..headers.addAll(req.headers)
      ..bodyBytes = req.bodyBytes;
    return http.Response.fromStream(await demo.client.send(copy));
  });
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => demo.chat(config, onReceive);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  const phase = String.fromEnvironment('MCP_PHASE', defaultValue: 'after');
  final dir = Directory('../out/mcp/$phase')..createSync(recursive: true);
  for (final mobile in [false, true]) {
    for (final entry in {
      'main': 'settings.mcp',
      'local': 'mcp.detail.local',
      'add': 'mcp.create',
      'failed': 'mcp.create.failed',
      if (phase == 'after') 'tools': 'mcp.detail.local',
    }.entries) {
      final name = '${mobile ? 'mobile-light' : 'desktop-dark'}-${entry.key}';
      testWidgets(name, (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = mobile ? const Size(390, 844) : const Size(1440, 1000);
        tester.platformDispatcher.platformBrightnessTestValue = mobile
            ? ui.Brightness.light
            : ui.Brightness.dark;
        final session = Scenario.find(entry.value)!.create();
        addTearDown(session.dispose);
        if (entry.key == 'tools') session.initialRoute = '/settings/mcp/studio-1~filesystem/tools';
        final backend = session.backend;
        final servers = backend.resources['/api/mcp'] as List;
        final agent = servers.firstWhere((s) => s['status'] == 'needs_auth');
        agent['source'] = 'agent';
        agent['title'] = 'Atlas';
        final env = backend.envs.firstWhere((e) => e['name'] == 'studio-1');
        final tools = [
          'read_file',
          'write_file',
          'list_directory',
          for (final verb in ['list', 'read', 'create', 'update', 'delete', 'search', 'copy', 'move'])
            for (final item in ['documents', 'folders', 'projects', 'notes', 'archives', 'images', 'reports'])
              '${verb}_$item',
        ];
        (env['mcp_tools'] as Map)['filesystem'] = tools;
        final local = (env['mcp_servers'] as List).firstWhere((s) => s['name'] == 'filesystem');
        local['tools'] = tools.length;
        local['tool_names'] = tools;
        final failure = _Failure(backend);
        if (entry.key == 'failed') {
          session.config = CoreConfig(
            baseUrl: session.config!.baseUrl,
            token: session.config!.token,
            backend: failure,
          );
        }
        final key = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: key,
            child: LocaleScope(
              notifier: LocaleController.preview(const Locale('ko')),
              child: UnumApp(session: session),
            ),
          ),
        );
        await tester.pumpAndSettle();
        if (entry.key == 'failed') {
          expect(failure.triggered, isTrue);
          if (phase == 'after') expect(find.textContaining('Windows에서 연결된 폴더'), findsWidgets);
        }
        if (phase == 'after' && entry.key == 'main') {
          expect(find.textContaining('Unum이 추가함'), findsNothing);
          expect(find.text('Unum의 서버 추가 허용').hitTestable(), findsOneWidget);
          expect(find.text('Atlas'), findsOneWidget);
        }
        if (phase == 'after' && entry.key == 'local') {
          expect(find.text('read_file'), findsNothing);
          expect(find.text('도구 59개'), findsOneWidget);
        }
        if (entry.key == 'tools') expect(find.textContaining('59'), findsWidgets);
        if (phase == 'before' && entry.key == 'main') {
          expect(find.textContaining('Unum이 추가함'), findsOneWidget);
        }
        if (phase == 'before' && entry.key == 'local') expect(find.text('도구(59)'), findsOneWidget);
        Future<void> capture(String suffix) async {
          final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          await tester.runAsync(() async {
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            image.dispose();
            await File('${dir.path}/$name$suffix.png').writeAsBytes(data!.buffer.asUint8List());
          });
        }

        await capture('');
        if (entry.key == 'failed') {
          final button = find.text('자세히');
          expect(button, findsOneWidget);
          {
            await tester.ensureVisible(button.first);
            await tester.pumpAndSettle();
            await tester.tap(button.first);
            await tester.pumpAndSettle();
            final raw = find.textContaining('os error 448', findRichText: true);
            expect(raw, findsWidgets);
            if (raw.evaluate().isNotEmpty) {
              await tester.ensureVisible(raw.first);
              await tester.pumpAndSettle();
            }
            await capture('-details');
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 16));
      });
    }
  }
}
