import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/pages/capture_renderer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('net.tinyrack.unum/capsule-capture');
  const attack = '</script><script>parent.evil=true</script>한글';
  const bundle = {'html': attack, 'js': '', 'css': '', 'internet': false};
  const packet = '[1,"GET","/api/test",null,null]';
  const response = '[200,"text/plain","한글"]';
  late CaptureRenderer renderer;
  late Completer<Map> started;
  late List<MethodCall> calls;
  Future<void> message(String data, {String id = 'test'}) async {
    final bytes = channel.codec.encodeMethodCall(MethodCall('message', {'id': id, 'data': data}));
    await messenger.handlePlatformMessage(channel.name, bytes, null);
  }

  Future<({String jpeg, Map<String, dynamic> info})> render({
    CaptureRenderer? owner,
    Map<String, dynamic> source = bundle,
    Future<String> Function(String)? request,
  }) => (owner ?? renderer).render(
    id: 'test',
    bundle: source,
    width: 390,
    height: 844,
    dark: true,
    request: request ?? (_) async => response,
  );
  setUp(() {
    started = Completer();
    renderer = CaptureRenderer();
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'supported':
          return true;
        case 'start':
          started.complete(call.arguments as Map);
          return null;
        case 'snapshot':
          return Uint8List.fromList([255, 216, 255, 217]);
        default:
          return null;
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));
  test('Android model payload stays outside the sandbox markup and travels in bounded chunks', () {
    final data = base64Encode(Uint8List(1048577)..last = 17);
    final transport = FilePayload(android: true);
    final shell = interactiveFileShell(
      '<script id="source" type="application/octet-stream">$data</script>',
      dark: true,
      native: true,
      payload: transport,
    );
    expect(shell.length, lessThan(10000));
    expect(shell, contains("postMessage('file-part')"));
    expect(shell, contains('new Uint8Array(1048577)'));
    expect(shell, isNot(contains('allow-same-origin')));
    expect(transport.pending, isTrue);
    final parts = <String>[];
    while (transport.pending) {
      final part = transport.next();
      expect(part.length, lessThanOrEqualTo(FilePayload.chunk));
      expect(part.length % 4, 0);
      parts.add(part);
    }
    expect(parts.join(), data);
  });

  test('large HTML shells use bounded WebView2 data messages', () {
    final source = '한글' * 360000;
    final payload = FilePayload();
    final shell = staticFileShell(source, dark: false, thumbnail: true, snapshot: true, payload: payload);
    expect(shell.length, lessThan(10000));
    expect(shell, isNot(contains('allow-scripts')));
    final parts = <String>[];
    while (payload.pending) {
      final part = payload.next();
      expect(part.length, lessThanOrEqualTo(FilePayload.chunk));
      parts.add(part);
    }
    expect(utf8.decode(base64Decode(parts.join())), source);
  });
  test('interactive preview isolates file bytes without a capsule bridge', () {
    for (final native in [true, false]) {
      final shell = interactiveFileShell(attack, dark: false, native: native);
      expect(shell, contains("frame.setAttribute('sandbox', 'allow-scripts')"));
      expect(shell, isNot(contains('allow-same-origin')));
      expect(shell, isNot(contains('unumMountCapsule')));
      expect(shell, isNot(contains('parent.evil')));
      final payload = RegExp(r"mount\('([^']+)'\)").firstMatch(shell)![1]!;
      final child = utf8.decode(base64Decode(payload));
      expect(child, contains("connect-src 'none'"));
      expect(child, endsWith(attack));
    }
  });
  test('static preview shell keeps files opaque and never serves API requests', () async {
    final pending = renderer.staticThumbnail(attack, dark: true);
    final args = await started.future;
    final shell = args['html'] as String;
    expect(shell, contains("frame.setAttribute('sandbox', '')"));
    expect(shell, isNot(contains('parent.evil')));
    expect(shell, isNot(contains('unumMountCapsule')));
    expect(shell, isNot(contains('allow-scripts')));
    final check = expectLater(pending, throwsStateError);
    await message(packet, id: args['id'] as String);
    await check;
    expect(calls.map((c) => c.method), ['supported', 'start', 'stop']);
  });
  test('adjacent static previews serialize and skip cancelled cards', () async {
    final first = renderer.staticThumbnail('one', dark: false);
    final skipped = CaptureRenderer();
    final second = skipped.staticThumbnail('two', dark: false);
    final third = CaptureRenderer().staticThumbnail('three', dark: false);
    final args = await started.future;
    skipped.cancel();
    started = Completer();
    await message('done:{}', id: args['id'] as String);
    expect(await first, isNotNull);
    expect(await second, isNull);
    final last = await started.future;
    await message('done:{}', id: last['id'] as String);
    expect(await third, isNotNull);
    expect(calls.where((c) => c.method == 'start'), hasLength(2));
  });
  test('static preview snapshot is scoped to the matching ID', () async {
    final pending = renderer.staticThumbnail('sample', dark: false);
    final args = await started.future;
    await message('done:{}', id: 'other');
    await message('done:{}', id: args['id'] as String);
    expect(await pending, [255, 216, 255, 217]);
  });
  test('offline shell carries only encoded data and scopes messages to one view', () async {
    expect(await captureSupported(), isTrue);
    final shot = render();
    final args = await started.future;
    expect(args['width'], 390);
    expect(args['height'], 844);
    expect(args['dark'], true);
    final html = args['html'] as String;
    expect(html, isNot(contains('parent.evil')));
    expect(html, isNot(contains('allow-same-origin')));
    expect(html, contains('document.querySelectorAll(selector)'));
    expect(html, contains('overflowX:scrollWidth'));
    final encoded = RegExp('data-bundle="([^"]+)"').firstMatch(html)![1]!;
    expect(jsonDecode(utf8.decode(base64Decode(encoded)))['html'], attack);
    await message('stopped', id: 'other');
    await message(packet);
    expect(calls.last.arguments, {'id': 'test', 'data': base64Encode(utf8.encode(response))});
    await message('done:{"text":"ok","requests":42,"dark":false}');
    final result = await shot;
    expect(result.info, {'text': 'ok', 'requests': 1, 'dark': true});
    expect(base64Decode(result.jpeg), [255, 216, 255, 217]);
    expect(calls.map((c) => c.method), ['supported', 'start', 'reply', 'snapshot', 'stop']);
  });
  test('cancel during request suppresses late replies and releases exclusive channel', () async {
    final pending = Completer<String>();
    final entered = Completer<void>();
    final shot = render(
      request: (_) {
        entered.complete();
        return pending.future;
      },
    );
    await started.future;
    final other = CaptureRenderer();
    await expectLater(render(owner: other), throwsStateError);
    other.cancel();
    final inbound = message(packet);
    await entered.future;
    final check = expectLater(shot, throwsStateError);
    renderer.cancel();
    await check;
    pending.complete(response);
    await inbound;
    expect(calls.map((c) => c.method), ['start', 'stop']);
  });
  test('reject online, excessive actions and nonlocal requests', () async {
    await expectLater(render(source: {...bundle, 'internet': true}), throwsFormatException);
    await expectLater(render(source: {...bundle, 'actions': List.filled(13, {})}), throwsFormatException);
    final check = expectLater(render(), throwsFormatException);
    await started.future;
    await message(packet.replaceFirst('/api/', 'https://'));
    await check;
    expect(calls.map((c) => c.method), ['start', 'stop']);
  });
  test('stopped aborts and disposes without snapshot', () async {
    final check = expectLater(render(), throwsStateError);
    await started.future;
    await message('stopped');
    await check;
    expect(calls.map((c) => c.method), ['start', 'stop']);
  });

  test('ninth request fails before invoking the backend', () async {
    var requests = 0;
    final check = expectLater(
      render(
        request: (_) async {
          requests++;
          return response;
        },
      ),
      throwsFormatException,
    );
    await started.future;
    for (var seq = 1; seq <= 9; seq++) {
      await message(packet.replaceFirst('[1,', '[$seq,'));
    }
    await check;
    expect(requests, 8);
    expect(calls.last.method, 'stop');
  });

  test('cancel before bootstrap never creates a native surface', () async {
    final check = expectLater(render(), throwsStateError);
    renderer.cancel();
    await check;
    await Future<void>.delayed(Duration.zero);
    expect(calls, isEmpty);
  });
}
