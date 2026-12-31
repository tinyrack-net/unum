import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/stream_wire.dart';
import 'package:unum_app/src/core_client.dart';

void main() {
  const uuid = '11111111-1111-4111-8111-111111111111';
  const headers = {'content-type': 'application/octet-stream'};
  const name = '한 글+&%.txt';
  final root = CoreConfig.connectOrigin;
  final upload = root.resolve('/api/attachments?name=a');
  final discard = root.resolve('/api/attachments/$uuid');
  final failed = throwsA(isA<http.ClientException>());
  late ConnectReadClient client;
  late StreamController<ConnectStreamFrame> input;
  late List<ConnectStreamFrame> sent;
  late Future<void> Function(ConnectStreamFrame) write;
  void reply(int id, ConnectStreamKind kind, [String data = '']) =>
      input.add(ConnectStreamFrame(id: id, kind: kind, payload: utf8.encode(data)));
  void ok(int id, String data) {
    reply(id, ConnectStreamKind.response, '{"status":200}');
    reply(id, ConnectStreamKind.data, data);
    reply(id, ConnectStreamKind.finish);
  }

  void credit(int id) => reply(id, ConnectStreamKind.binary);
  void start() {
    input = StreamController(sync: true);
    sent = [];
    write = (frame) async {};
    client = ConnectReadClient(
      origin: root,
      frames: input.stream,
      sendFrame: (frame) {
        sent.add(frame);
        return write(frame);
      },
    );
    addTearDown(() async {
      client.close();
      await input.close();
    });
  }

  test('CoreApi upload waits for each credit while discard and GET complete independently', () async {
    start();
    final api = CoreApi(CoreConfig.connect(client));
    final bytes = Uint8List(65537)..last = 255;
    final result = api.uploadAttachment(name, bytes);
    await pumpEventQueue();
    expect(utf8.decode(sent.single.payload), jsonEncode({'upload': name, 'length': 65537}));
    final id = sent.single.id;
    credit(id);
    await pumpEventQueue();
    expect(sent, hasLength(2));
    expect(sent.last.kind, ConnectStreamKind.data);
    expect(sent.last.payload, bytes.sublist(0, 65536));
    await expectLater(client.post(upload, headers: headers), failed);
    final other = api.discardAttachment(uuid);
    final read = client.get(root.resolve('/api/me'));
    await pumpEventQueue();
    expect(utf8.decode(sent[2].payload), '{"discard":"$uuid"}');
    ok(sent[3].id, 'me');
    ok(sent[2].id, 'null');
    await other;
    expect((await read).body, 'me');
    credit(id);
    await pumpEventQueue();
    expect(sent, hasLength(5));
    expect(sent.last.payload, [255]);
    credit(id);
    await pumpEventQueue();
    expect(sent.last.kind, ConnectStreamKind.finish);
    expect(sent.last.payload, isEmpty);
    ok(id, jsonEncode({'id': uuid, 'name': name, 'mime': 'text/plain', 'size': 65537}));
    expect((await result).name, name);
    expect(sent.where((f) => f.id == sent[2].id).single.kind, ConnectStreamKind.open);
  });

  test('empty upload finishes on first credit; failure never replays', () async {
    start();
    final pending = expectLater(client.post(upload, headers: headers, body: <int>[]), failed);
    await pumpEventQueue();
    final id = sent.single.id;
    credit(id);
    await pumpEventQueue();
    reply(id, ConnectStreamKind.failure);
    credit(id);
    await pending;
    await pumpEventQueue();
    expect(sent.map((f) => f.kind), [ConnectStreamKind.open, ConnectStreamKind.finish]);
  });

  test('reject unrelated writes, ambiguous names, extra headers, oversized file locally', () async {
    start();
    for (final url in [
      'https://other.test/api/attachments?name=a',
      '/api/me?name=a',
      '/api/attachments?name=a#x',
      '/api/attachments?name=x&name=y',
      '/api/attachments?name=x&',
      '/api/attachments?name=',
      '/api/attachments?name=a%2Fb',
      '/api/attachments?name=%FF',
      '/api/attachments?name=%00',
    ]) {
      await expectLater(client.post(root.resolve(url), headers: headers), failed);
    }
    await expectLater(client.put(upload, headers: headers), failed);
    await expectLater(client.post(upload), failed);
    await expectLater(client.post(upload, headers: {...headers, 'authorization': 'mock'}), failed);
    await expectLater(client.post(upload, headers: headers, body: Uint8List((32 << 20) + 1)), failed);
    await expectLater(client.delete(discard, headers: headers), failed);
    await expectLater(client.delete(discard, body: [1]), failed);
    await expectLater(client.delete(discard.replace(query: 'a')), failed);
    await expectLater(client.delete(root.resolve('/api/attachments/bad')), failed);
    expect(sent, isEmpty);
  });

  test('abort suppresses queued data and late credits', () async {
    start();
    final gate = Completer<void>();
    write = (_) => gate.future;
    final abort = Completer<void>();
    final request = http.AbortableRequest('POST', upload, abortTrigger: abort.future)
      ..headers.addAll(headers)
      ..bodyBytes = [1];
    final pending = expectLater(client.send(request), throwsA(isA<http.RequestAbortedException>()));
    await pumpEventQueue();
    credit(sent.single.id);
    abort.complete();
    await pending;
    credit(sent.single.id);
    gate.complete();
    await pumpEventQueue();
    expect(sent.map((f) => f.kind), [ConnectStreamKind.open, ConnectStreamKind.cancel]);
  });

  test('invalid credit, duplicate credit and early response cancel only that channel', () async {
    start();
    for (final kind in [ConnectStreamKind.binary, ConnectStreamKind.response, null]) {
      final pending = expectLater(client.post(upload, headers: headers, body: [1]), failed);
      await pumpEventQueue();
      final id = sent.last.id;
      if (kind == null) {
        credit(id);
        credit(id);
      } else {
        reply(id, kind, '{"status":200}');
      }
      await pending;
      await pumpEventQueue();
      expect(sent.last.kind, ConnectStreamKind.cancel);
    }
    expect(sent, hasLength(6));
  });

  test('failed Data write is terminal and never replayed', () async {
    start();
    write = (frame) async {
      if (frame.kind == ConnectStreamKind.data) throw StateError('lost');
    };
    final pending = expectLater(client.post(upload, headers: headers, body: [1]), failed);
    await pumpEventQueue();
    credit(sent.single.id);
    await pending;
    await pumpEventQueue();
    expect(sent.map((f) => f.kind), [ConnectStreamKind.open, ConnectStreamKind.data]);
  });

  testWidgets('stalled upload and discard time out without retries', (tester) async {
    start();
    final a = expectLater(client.post(upload, headers: headers), failed);
    final b = expectLater(client.delete(discard), failed);
    await tester.pump();
    await tester.pump(const Duration(seconds: 16));
    expect(sent.last.kind, ConnectStreamKind.cancel);
    expect(sent.last.id, sent.first.id);
    await tester.pump(const Duration(seconds: 105));
    await Future.wait([a, b]);
    expect(sent.where((f) => f.kind == ConnectStreamKind.cancel), hasLength(2));
    expect(sent, hasLength(4));
  });
}
