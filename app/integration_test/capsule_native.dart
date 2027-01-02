// Drives a real WebView with owner-authenticated capsule routes on the isolated test stack.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/pages/capsule_browser.dart';
import 'package:unum_app/src/queries.dart';

// Observe the authenticated reply in the client, never in capsule storage.
class _ObservedApi extends CoreApi {
  _ObservedApi(super.config);
  bool complete = false;

  final _pending = <String, List<int>>{};

  void _observe(String body) {
    if (jsonDecode(body)['value'] == '완료') complete = true;
  }

  @override
  Future<CapsuleHttpOutput> capsuleHttp(
    String id, {
    required int revision,
    required CapsuleRequest request,
    bool browser = false,
  }) async {
    final result = await super.capsuleHttp(id, revision: revision, request: request, browser: browser);
    if (browser &&
        request.path == '/api/state' &&
        request.method == 'POST' &&
        result.response.status == 200) {
      if (result.stream case final stream?) {
        _pending[stream] = [];
      } else {
        _observe(result.response.body);
      }
    }
    return result;
  }

  // Observe the view's own pulls. Never consume the stream a second time.
  @override
  Future<({bool done, String chunk})> capsuleBrowserStream(
    String id, {
    required String stream,
    required int revision,
    required int part,
    required bool cancel,
  }) async {
    final reply = await super.capsuleBrowserStream(
      id,
      stream: stream,
      revision: revision,
      part: part,
      cancel: cancel,
    );
    if (cancel) {
      _pending.remove(stream);
    } else if (_pending[stream] case final bytes?) {
      bytes.addAll(base64Decode(reply.chunk));
      if (reply.done) {
        _pending.remove(stream);
        _observe(utf8.decode(bytes));
      }
    }
    return reply;
  }
}

Future<void> checkNativeCapsule(WidgetTester tester, String base, String token) async {
  if (!await capsuleBrowserAvailable()) {
    expect(Platform.isLinux, isTrue);
    return;
  }
  final api = _ObservedApi(CoreConfig(baseUrl: base, token: token));
  final queries = SessionQueries(api);
  addTearDown(queries.dispose);
  final fresh = await api.importCapsule(
    jsonEncode({
      'format': 'unum-capsule-v1',
      'title': 'Native test',
      'files': {
        'server.js': r'''export default {async fetch(r,e){
        if ('capsuleNames' in e || r.headers.get('authorization')) return new Response('forbidden',{status:403});
        if ('storage' in e || 'sql' in e || 'kv' in e || 'db' in e) return new Response('unexpected storage',{status:500});
        return Response.json({value:r.method==='POST' ? (await r.json()).result : '준비'});
      }}''',
        'public/app.html': '<main><small>UNUM · CAPSULE</small><h1>오늘의 목표</h1><div>산책 30분</div><div>책 20쪽 읽기</div><p id="status">연결 중</p></main>',
        'public/app.css': 'body{margin:0;background:#f2f3fa;color:#252639;font:18px system-ui}main{max-width:580px;margin:7vh auto;padding:20px}small{color:#6553c9;font-weight:bold}div,p{background:white;border-radius:18px;padding:22px;margin:12px 0}p{color:white;background:#6050c7}',
        'public/app.js': r'''(async()=>{
        if (self===top || self.origin!=='null') return;
        try {void parent.document;return;} catch {}
        for (const key of ['localStorage','sessionStorage','indexedDB','caches','cookieStore','openDatabase']) {
          try { if (self[key] != null) return; } catch {}
        }
        try { document.cookie='probe=1'; if(document.cookie) return; } catch {}
        try { if (navigator.storage || navigator.serviceWorker) return; } catch {}
        const {value}=await (await fetch('/api/state')).json();
        if(value!=='준비') return;
        document.getElementById('status').textContent='데이터 연결 완료';
        const after=await (await fetch('/api/state',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({result:'확인'})})).json();
        if(after.value==='확인') await (await fetch('/api/state',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({result:'완료'})})).json();
      })()''',
      },
    }),
  );
  expect(fresh.canRunBrowser, isTrue);
  final card = (await api.capsulePage(id: fresh.id)).items.single;
  var failed = false;
  await tester.pumpWidget(
    MediaQuery.fromView(
      view: tester.view,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: SafeArea(
          child: CapsuleBrowser(
            queries: queries,
            card: card,
            onFailure: () {
              failed = true;
            },
          ),
        ),
      ),
    ),
  );
  for (var i = 0; i < 125 && !api.complete && !failed; i++) {
    await tester.pump(const Duration(milliseconds: 160));
  }
  expect(failed, isFalse, reason: 'Native capsule stopped before completing bridge round trip');
  expect(api.complete, isTrue, reason: 'Storage isolation or authenticated GET/POST round trip failed');
  // Marker consumed by scripts/android_native.py.
  debugPrint('ok   native capsule round trip');
  // Only the disposable Xvfb test display; never capture a real desktop.
  if (Platform.isLinux && Platform.environment['UNUM_TEST_CAPSULE_XVFB'] == '1') {
    final display = Platform.environment['DISPLAY']!;
    final out = Platform.environment['OUT']!;
    final shot = await Process.run('ffmpeg', [
      '-loglevel',
      'error',
      '-f',
      'x11grab',
      '-video_size',
      '1280x720',
      '-i',
      display,
      '-frames:v',
      '1',
      '-threads',
      '1',
      '$out/capsule-linux.png',
    ]);
    expect(shot.exitCode, 0, reason: shot.stderr.toString());
  }
  if (Platform.isAndroid) await tester.pump(const Duration(seconds: 4));
  await api.setCapsulePermissions(card, browser: false);
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}
