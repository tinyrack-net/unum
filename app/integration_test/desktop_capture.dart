// Real desktop WebView + authenticated device link against the no-CDP mock stack.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:tinyrack_ui/tinyrack_ui.dart' show TRSwitch;
import 'package:unum_app/src/pages/capture_renderer.dart';

Future<void> checkDesktopCapture(WidgetTester t, String base, String token, {String? hostName}) async {
  if (!await captureSupported()) {
    expect(Platform.isLinux, isTrue);
    return;
  }
  final toggle = find.byWidgetPredicate((w) => w is TRSwitch && w.semanticLabel == 'Capsule screenshots');
  if (hostName == null) {
    await t.ensureVisible(toggle);
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(toggle).checked, isFalse);
  } else {
    expect(toggle, findsNothing);
  }
  Future<void> switchCapture(bool enabled) async {
    await t.tap(toggle.hitTestable());
    await t.pumpAndSettle();
    expect(t.widget<TRSwitch>(toggle).checked, enabled);
  }

  if (hostName == null) await switchCapture(true);
  final prefix = hostName == null ? 'capture' : 'local-capture';
  final out = Platform.environment['OUT'];
  if (Platform.isLinux && Platform.environment['UNUM_TEST_POD_XVFB'] == '1' && out != null) {
    await Process.run('ffmpeg', [
      '-loglevel',
      'error',
      '-f',
      'x11grab',
      '-video_size',
      '1280x720',
      '-i',
      Platform.environment['DISPLAY']!,
      '-frames:v',
      '1',
      '-threads',
      '1',
      '$out/$prefix-settings.png',
    ]);
  }
  // Draft captures require interactive browser consent. Allow all never prompts.
  final policyUrl = Uri.parse('$base/api/settings/policy');
  final headers = {'authorization': 'Bearer $token', 'content-type': 'application/json'};
  final policy = jsonDecode((await http.get(policyUrl, headers: headers)).body) as Map;
  Future<Map> setMode(String mode, Object revision) async {
    final body = jsonEncode({...policy, 'mode': mode, 'revision': revision});
    final response = await http.put(policyUrl, headers: headers, body: body);
    expect(response.statusCode, 200);
    return jsonDecode(response.body) as Map;
  }

  final smart = await setMode('smart', policy['revision']);
  final ws = await WebSocket.connect('${base.replaceFirst('http', 'ws')}/ws?token=$token');
  try {
    ws.add(jsonEncode({'type': 'open', 'id': null}));
    final args = {
      'name': 'capsule_capture',
      'arguments': {
        'files': {
          'server.js': '''export default {async fetch(r,e){if(r.method==='POST') await e.storage.set('n',1);return Response.json({n:await e.storage.get('n')??0})}}''',
          'public/app.html': '<main><small>UNUM &nbsp; / &nbsp; DAILY</small><h1>오늘의 목표</h1><p>산책 30분</p><p>책 20쪽 읽기</p><button id="add">완료하기</button><h2 id="result"></h2></main>',
          'public/app.css': 'body{background:#131926;color:#fafafa;font:18px system-ui;margin:0}main{max-width:540px;margin:8vh auto;padding:24px}small,h2{color:#b2aaff}p,button{padding:20px;border-radius:16px;background:#242c42}button{background:#6956da;color:white;font:inherit;border:none;width:100%}',
          'public/app.js': '''const label=document.querySelector('#result');async function refresh(method){const r=await fetch('/api/goal',{method});label.textContent=(await r.json()).n+' / 2 완료'}if(self!==top && self.origin==='null'){refresh('GET');document.querySelector('#add').onclick=()=>refresh('POST')}''',
        },
        'viewports': ['mobile', 'desktop'],
        'theme': 'dark',
        'actions': [
          {'expectText': '#result', 'value': '0 / 2'},
          {'click': '#add'},
          {'expectText': '#result', 'value': '1 / 2'},
        ],
      },
    };
    ws.add(
      jsonEncode({
        'type': 'user_message',
        'text': '@call tool_execute ${jsonEncode(args)}\n@say images={{images}}',
      }),
    );
    var approvals = 0;
    final shots = <Map>[];
    final result = StringBuffer();
    await for (final data in ws.timeout(const Duration(seconds: 35))) {
      final ev = jsonDecode(data as String) as Map;
      if (ev['type'] == 'request') {
        final request = ev['request'];
        expect(request['tool'], 'capsule_capture');
        expect(request['arguments']['capture_device'], hostName ?? 'Test PC');
        expect(++approvals, 1);
        ws.add(
          jsonEncode({
            'type': 'respond',
            'request': ev['id'],
            'response': {'type': 'approve'},
          }),
        );
      }
      if (ev['type'] == 'assistant_attachment') shots.add(ev['file'] as Map);
      if (ev['type'] == 'tool_result') result.write(ev['output']);
      if (ev['type'] == 'error') fail(ev['message'] as String);
      if (ev['type'] == 'turn_done') break;
    }
    expect(approvals, 1, reason: result.toString());
    expect(shots.length, 2, reason: result.toString());
    final views = jsonDecode(result.toString())['untrusted_diagnostics'] as List;
    expect(views.length, 2);
    for (var i = 0; i < 2; i++) {
      final view = views[i];
      expect(view['actionsOk'], true, reason: view.toString());
      expect(view['api'].length, 2);
      expect(view['text'], contains('1 / 2 완료'));
      expect(shots[i]['width'], i == 0 ? 390 : 1440);
      expect(shots[i]['height'], i == 0 ? 844 : 900);
      if (out != null) {
        final r = await http.get(
          Uri.parse('$base/api/attachments/${shots[i]['id']}'),
          headers: {'authorization': 'Bearer $token'},
        );
        expect(r.statusCode, 200);
        await File('$out/$prefix-$i.jpg').writeAsBytes(r.bodyBytes);
      }
    }
    stdout.writeln('ok   $prefix without CDP: one approval, two isolated views and local API actions');
  } finally {
    await ws.close();
    await setMode(policy['mode'], smart['revision']);
    if (hostName == null) await switchCapture(false);
  }
}
