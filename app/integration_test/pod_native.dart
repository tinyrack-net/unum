// Drives a real WebView with owner-authenticated capsule routes on the isolated test stack.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/pages/pod_browser.dart';
import 'package:unum_app/src/queries.dart';

Future<void> checkNativePod(WidgetTester tester, String base, String token) async {
  if (!await podBrowserAvailable()) {
    expect(Platform.isLinux, isTrue);
    return;
  }
  final api = CoreApi(CoreConfig(baseUrl: base, token: token));
  final queries = SessionQueries(api);
  addTearDown(queries.dispose);
  final fresh = await api.importPod(
    jsonEncode({
      'format': 'unum-capsule-v1',
      'title': 'Native test',
      'files': {
        'server.js': r'''export default {async fetch(r,e){
        if ('capsuleNames' in e || r.headers.get('authorization')) return new Response('forbidden',{status:403});
        if (r.method==='POST') await e.storage.set('result',(await r.json()).result);
        return Response.json({value:await e.storage.get('result')??'준비'});
      }}''',
        'public/app.html': '<main><small>UNUM · CAPSULE</small><h1>오늘의 목표</h1><div>산책 30분</div><div>책 20쪽 읽기</div><p id="status">연결 중</p></main>',
        'public/app.css': 'body{margin:0;background:#f2f3fa;color:#252639;font:18px system-ui}main{max-width:580px;margin:7vh auto;padding:20px}small{color:#6553c9;font-weight:bold}div,p{background:white;border-radius:18px;padding:22px;margin:12px 0}p{color:white;background:#6050c7}',
        'public/app.js': r'''(async()=>{
        if (self===top || self.origin!=='null') return;
        try {void parent.document;return;} catch {}
        const {value}=await (await fetch('/api/state')).json();
        if(value!=='준비') return;
        document.getElementById('status').textContent='데이터 연결 완료';
        await fetch('/api/state',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({result:'확인'})});
        const after=await (await fetch('/api/state')).json();
        if(after.value==='확인') await fetch('/api/state',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({result:'완료'})});
      })()''',
      },
    }),
  );
  expect(fresh.canRunBrowser, isTrue);
  final pod = (await api.capsuleLibrary()).firstWhere((p) => p.id == fresh.id);
  var failed = false;
  await tester.pumpWidget(
    MediaQuery.fromView(
      view: tester.view,
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: SafeArea(
          child: PodBrowser(
            queries: queries,
            pod: pod,
            onFailure: () {
              failed = true;
            },
          ),
        ),
      ),
    ),
  );
  var generation = 0;
  for (var i = 0; i < 125 && generation < 2 && !failed; i++) {
    await tester.pump(const Duration(milliseconds: 160));
    if (i % 3 == 0) generation = (await api.capsuleLibrary()).firstWhere((p) => p.id == pod.id).generation;
  }
  expect(
    failed,
    isFalse,
    reason: 'Native capsule stopped before completing bridge round trip, generation=$generation',
  );
  expect(generation, 2, reason: 'Native capsule did not finish its authenticated GET/POST sequence');
  final read = await api.podHttp(
    pod.id,
    revision: pod.revision,
    browser: true,
    request: const PodRequest(method: 'GET', path: '/api/state'),
  );
  expect(jsonDecode(read.response.body)['value'], '완료');
  // Marker consumed by scripts/android-test.ps1.
  debugPrint('ok   native pod round trip');
  // Only the disposable Xvfb test display; never capture a real desktop.
  if (Platform.isLinux && Platform.environment['UNUM_TEST_POD_XVFB'] == '1') {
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
      '$out/pod-linux.png',
    ]);
    expect(shot.exitCode, 0, reason: shot.stderr.toString());
  }
  if (Platform.isAndroid) await tester.pump(const Duration(seconds: 4));
  await api.setPodPermissions(pod, internet: false, personalData: false, browser: false);
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpAndSettle();
}
