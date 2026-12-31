import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/stream_wire.dart';

void main() {
  const root = 'https://example.test:8443';
  const uuid = '11111111-1111-4111-8111-111111111111';
  final me = Uri.parse('$root/api/me');
  final failed = throwsA(
    isA<http.ClientException>().having((e) => e.toString(), 'safe', isNot(contains('private'))),
  );
  late StreamController<ConnectStreamFrame> input;
  late List<ConnectStreamFrame> sent;
  late ConnectReadClient client;
  late Future<void> Function(ConnectStreamFrame) write;
  ConnectReadClient create(String origin) =>
      ConnectReadClient(origin: Uri.parse(origin), frames: input.stream, sendFrame: (frame) => write(frame));
  void emit(int id, ConnectStreamKind kind, [String text = '']) =>
      input.add(ConnectStreamFrame(id: id, kind: kind, payload: utf8.encode(text)));
  void response(int id, [Map<String, Object> fields = const {'status': 200}]) =>
      emit(id, ConnectStreamKind.response, jsonEncode(fields));
  void finish(int id) => emit(id, ConnectStreamKind.finish);
  setUp(() {
    input = StreamController(sync: true);
    sent = [];
    write = (frame) async {
      sent.add(frame);
    };
    client = create(root);
  });
  tearDown(() async {
    client.close();
    await input.close();
  });

  test('one Open per read, origin-form JSON, interleaved responses and range headers', () async {
    final a = client.get(me);
    final b = client.get(Uri.parse('$root/api/attachments/$uuid'), headers: {'Range': 'bytes=1-3'});
    await pumpEventQueue();
    expect(sent.map((f) => f.id), [1, 2]);
    expect(sent.every((f) => f.kind == ConnectStreamKind.open), isTrue);
    expect(utf8.decode(sent.first.payload), '{"path":"/api/me"}');
    expect(utf8.decode(sent.last.payload), '{"path":"/api/attachments/$uuid","range":"bytes=1-3"}');
    response(2, {
      'status': 206,
      'content_type': 'application/octet-stream',
      'content_length': 3,
      'content_range': 'bytes 1-3/6',
      'accept_ranges': 'bytes',
    });
    emit(2, ConnectStreamKind.data, 'b');
    response(1);
    emit(1, ConnectStreamKind.data, 'ok');
    finish(1);
    emit(2, ConnectStreamKind.data, 'cd');
    finish(2);
    expect((await a).body, 'ok');
    final result = await b;
    expect(result.statusCode, 206);
    expect(result.body, 'bcd');
    expect(result.headers, {
      'content-length': '3',
      'content-type': 'application/octet-stream',
      'content-range': 'bytes 1-3/6',
      'accept-ranges': 'bytes',
    });
    expect(sent, hasLength(2));
  });
  test('remaining allowed routes, pagination and suffix range', () async {
    for (final path in [
      '/api/conversations',
      '/api/status',
      '/api/envs',
      '/api/projects',
      '/api/projects?limit=100&cursor=x_Y-2',
      '/api/projects/$uuid',
      '/api/projects/$uuid/conversation-count',
      '/api/conversations/$uuid/summary',
      '/api/conversations/page',
      '/api/conversations/page?project=$uuid&limit=2&cursor=A_b-1',
      '/api/files/$uuid',
      '/api/attachments/$uuid/thumbnail',
    ]) {
      final pending = client.get(Uri.parse('$root$path'), headers: {'range': 'bytes=-3'});
      await pumpEventQueue();
      expect(jsonDecode(utf8.decode(sent.last.payload)), {'path': path, 'range': 'bytes=-3'});
      response(sent.last.id, {'status': 416});
      finish(sent.last.id);
      expect((await pending).statusCode, 416);
    }
  });
  test('reject unsafe origins, methods, identity, query, body and malformed ranges locally', () async {
    for (final value in [
      'http://example.test',
      '$root/path',
      '$root?private',
      '$root#private',
      'https://private@example.test',
    ]) {
      expect(() => create(value), throwsArgumentError);
    }
    for (final target in [
      '/api/me',
      'https://example.test/api/me',
      'https://other.test:8443/api/me',
      'https://private@example.test:8443/api/me',
      '$root/api/admin',
      '$root/api/envs/host/home',
      '$root/api/projects?project=x',
      '$root/api/projects?owner=x',
      '$root/api/status?owner=x',
      '$root/api/projects/bad/conversation-count',
      '$root/api/conversations/bad/summary',
      '$root/api/me?token=private',
      '$root/api/me#private',
      '$root/api/files/bad',
      '$root/api/attachments/$uuid/other',
      '$root/api/conversations/page?cursor=x%26private',
      '$root/api/conversations/page?owner=private',
    ]) {
      await expectLater(client.get(Uri.parse(target)), failed);
    }
    await expectLater(client.post(me, body: 'private'), failed);
    await expectLater(client.send(http.Request('GET', me)..bodyBytes = [1]), failed);
    for (final key in ['Authorization', 'Cookie', 'Host', 'X-Test']) {
      await expectLater(client.get(me, headers: {key: 'private'}), failed);
    }
    for (final value in [
      'bytes=-',
      'bytes=9-1',
      'bytes=0-1,2-3',
      'bytes=1-\r\nprivate',
      'bytes=18446744073709551616-',
    ]) {
      await expectLater(client.get(me, headers: {'Range': value}), failed);
    }
    expect(sent, isEmpty);
  });
  test('opaque peer failure before and after response; status error omits cursor', () async {
    final a = expectLater(client.get(me), failed);
    final b = expectLater(client.get(me), failed);
    final c = expectLater(client.read(Uri.parse('$root/api/conversations/page?cursor=private')), failed);
    await pumpEventQueue();
    emit(1, ConnectStreamKind.failure, 'private');
    response(2);
    emit(2, ConnectStreamKind.failure, 'private');
    response(3, {'status': 401});
    finish(3);
    await Future.wait([a, b, c]);
    expect(sent, hasLength(3));
  });
  test('malformed response and sequencing errors cancel only their channel', () async {
    final errors = List.generate(8, (_) => expectLater(client.get(me), failed));
    final healthy = client.get(me);
    await pumpEventQueue();
    emit(1, ConnectStreamKind.data, 'private');
    response(2, {'status': 200, 'token': 'private'});
    response(3, {'status': 200, 'content_type': 'x\r\nprivate'});
    response(4);
    response(4);
    response(5, {'status': 200, 'content_length': 1});
    finish(5);
    response(6, {'status': 200, 'content_length': 0});
    emit(6, ConnectStreamKind.data, 'x');
    emit(7, ConnectStreamKind.response, 'private');
    finish(8);
    response(9);
    finish(9);
    await Future.wait(errors);
    expect((await healthy).statusCode, 200);
    await pumpEventQueue();
    expect(sent.where((f) => f.kind == ConnectStreamKind.cancel).map((f) => f.id), [1, 2, 3, 4, 5, 6, 7, 8]);
  });
  test('abort before headers and stream cancellation send one empty cancel each', () async {
    final abort = Completer<void>();
    final a = expectLater(
      client.send(http.AbortableRequest('GET', me, abortTrigger: abort.future)),
      throwsA(isA<http.RequestAbortedException>()),
    );
    final b = client.send(http.Request('GET', me));
    await pumpEventQueue();
    abort.complete();
    await a;
    response(2);
    await (await b).stream.listen((_) {}).cancel();
    finish(1);
    finish(2);
    await pumpEventQueue();
    expect(sent.skip(2).map((f) => f.id), [1, 2]);
    expect(sent.skip(2).every((f) => f.kind == ConnectStreamKind.cancel && f.payload.isEmpty), isTrue);
  });
  test('paused body has bounded buffering; unrelated reads still finish', () async {
    final pending = client.send(http.Request('GET', me));
    final other = client.get(me);
    await pumpEventQueue();
    response(1);
    final body = (await pending).stream;
    for (var i = 0; i < 10; i++) {
      emit(1, ConnectStreamKind.data, 'x');
    }
    response(2);
    finish(2);
    await expectLater(body.toBytes(), failed);
    expect((await other).statusCode, 200);
    expect(sent.last.kind, ConnectStreamKind.cancel);
  });
  test('channel cap, close is terminal and cancels outstanding opens once', () async {
    final pending = List.generate(16, (_) => expectLater(client.get(me), failed));
    await pumpEventQueue();
    await expectLater(client.get(me), failed);
    response(1);
    client.close();
    client.close();
    await Future.wait(pending);
    await pumpEventQueue(times: 30);
    expect(sent.where((f) => f.kind == ConnectStreamKind.cancel), hasLength(16));
    await expectLater(client.get(me), failed);
  });
  test('get cancels at the aggregate body limit even when the consumer keeps up', () async {
    final pending = expectLater(client.get(me), failed);
    await pumpEventQueue();
    response(1);
    final chunk = ConnectStreamFrame(
      id: 1,
      kind: ConnectStreamKind.data,
      payload: Uint8List(connectStreamMaxPayload),
    );
    for (var i = 0; i < 129; i++) {
      input.add(chunk);
      await Future<void>.delayed(Duration.zero);
    }
    await pending;
    expect(sent.last.kind, ConnectStreamKind.cancel);
  });
  for (final mode in ['EOF', 'input error', 'write error']) {
    test('$mode closes all channels without transport diagnostics', () async {
      if (mode == 'write error') write = (_) async => throw StateError('private');
      final a = expectLater(client.get(me), failed);
      final b = expectLater(client.get(me), failed);
      await pumpEventQueue();
      if (mode != 'write error') {
        response(1);
        if (mode == 'EOF') {
          await input.close();
        } else {
          input.addError(StateError('private'));
        }
      }
      await Future.wait([a, b]);
      await expectLater(client.get(me), failed);
    });
  }
}
