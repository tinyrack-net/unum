import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unum_app/src/connect/read_client.dart';
import 'package:unum_app/src/connect/stream_wire.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  const chat = '/ws?compact_runs=true&paged_items=true&lazy_tools=true&bounded_items=true';
  const events = '/api/events?sparse=true';
  final me = Uri.parse('https://example.test/api/me');
  final failure = isA<WebSocketChannelException>();
  late ConnectReadClient client;
  late StreamController<ConnectStreamFrame> input;
  late List<ConnectStreamFrame> sent;
  Completer<void>? barrier;
  void emit(int id, ConnectStreamKind kind, [String text = '']) =>
      input.add(ConnectStreamFrame(id: id, kind: kind, payload: utf8.encode(text)));
  void accept(int id) => emit(id, ConnectStreamKind.response, '{"status":101}');
  setUp(() {
    input = StreamController(sync: true);
    sent = [];
    barrier = null;
    client = ConnectReadClient(
      origin: me.resolve('/'),
      frames: input.stream,
      sendFrame: (f) async {
        sent.add(f);
        await barrier?.future;
      },
    );
  });
  tearDown(() async {
    client.close();
    await input.close();
  });

  test('one ID space: active GET and two sockets interleave independently', () async {
    final get = client.get(me);
    final a = client.openSocket(chat);
    final b = client.openSocket(events);
    await pumpEventQueue();
    expect(sent.map((f) => f.id), [1, 2, 3]);
    expect(sent.every((f) => f.kind == ConnectStreamKind.open), isTrue);
    expect(sent.map((f) => utf8.decode(f.payload)), [
      '{"path":"/api/me"}',
      '{"socket":"$chat"}',
      '{"socket":"$events"}',
    ]);
    emit(1, ConnectStreamKind.response, '{"status":200}');
    emit(1, ConnectStreamKind.data, 'a');
    accept(3);
    await b.ready;
    expect(() => a.sink.add('early'), throwsA(failure));
    accept(2);
    await a.ready;
    emit(2, ConnectStreamKind.text, 'first');
    emit(3, ConnectStreamKind.text, 'other');
    emit(2, ConnectStreamKind.text, 'last');
    emit(2, ConnectStreamKind.finish);
    emit(2, ConnectStreamKind.text, 'late');
    emit(1, ConnectStreamKind.data, 'b');
    emit(1, ConnectStreamKind.finish);
    emit(3, ConnectStreamKind.finish);
    expect(await a.stream.toList(), ['first', 'last']);
    expect(await b.stream.toList(), ['other']);
    expect((await get).body, 'ab');
    client.openSocket('/ws');
    await pumpEventQueue();
    expect(sent.last.id, 4);
  });

  test(
    'raw allowlist rejects credentials, URL normalization and unapproved options before allocation',
    () async {
      for (final path in [
        'wss://example.test/ws',
        '//other/ws',
        '/ws#x',
        '/ws?token=private',
        '/ws?',
        '/ws/../ws',
        '/ws?lazy_tools=true&lazy_tools=true',
        '/ws?lazy_tools=true%26token=x',
        '/ws?lazy_tools=false',
        '/ws?sparse=true',
        '/api/events?compact_runs=true',
        '/api/events?sparse=true&x=1',
        '/api/me',
        '/devices/ws',
      ]) {
        expect(() => client.openSocket(path), throwsA(failure), reason: path);
      }
      client.openSocket('/api/events');
      await pumpEventQueue();
      expect(sent.single.id, 1);
    },
  );

  test('blocked writes serialize Open, Text and graceful Cancel; unsent Open can be cancelled', () async {
    barrier = Completer();
    final a = client.openSocket('/ws');
    final b = client.openSocket(events);
    await pumpEventQueue();
    expect(sent.single.id, 1);
    await b.sink.close();
    await expectLater(b.ready, throwsA(failure));
    accept(1);
    await a.ready;
    a.sink.add('one');
    a.sink.add('two');
    final closed = a.sink.close();
    await pumpEventQueue();
    expect(sent, hasLength(1));
    barrier!.complete();
    await closed;
    await pumpEventQueue();
    expect(sent.map((f) => f.kind), [
      ConnectStreamKind.open,
      ConnectStreamKind.text,
      ConnectStreamKind.text,
      ConnectStreamKind.cancel,
    ]);
    expect(sent.every((f) => f.id == 1), isTrue);
    expect(sent.skip(1).map((f) => utf8.decode(f.payload)), ['one', 'two', '']);
  });

  test('subscription cancellation during handshake cancels once, even with late response', () async {
    final a = client.openSocket('/ws');
    await pumpEventQueue();
    await a.stream.listen(null).cancel();
    await expectLater(a.ready, throwsA(failure));
    accept(1);
    await a.sink.close();
    await pumpEventQueue();
    expect(sent.map((f) => f.kind), [ConnectStreamKind.open, ConnectStreamKind.cancel]);
  });

  test('invalid handshake/order and peer failure are terminal only for that ID', () async {
    final get = client.get(me);
    var id = 1;
    for (final (kind, body) in [
      (ConnectStreamKind.text, 'early'),
      (ConnectStreamKind.finish, ''),
      (ConnectStreamKind.response, '{"status":200}'),
      (ConnectStreamKind.response, '{"status":101,"x":1}'),
      (ConnectStreamKind.failure, 'private'),
    ]) {
      final s = client.openSocket('/ws');
      await pumpEventQueue();
      emit(++id, kind, body);
      await expectLater(s.ready, throwsA(failure));
      await expectLater(s.stream, emitsInOrder([emitsError(failure), emitsDone]));
    }
    emit(1, ConnectStreamKind.response, '{"status":200}');
    emit(1, ConnectStreamKind.finish);
    expect((await get).statusCode, 200);
    expect(sent.where((f) => f.kind == ConnectStreamKind.cancel).map((f) => f.id), [2, 3, 4, 5]);
  });

  test('reject duplicate response, binary, malformed UTF8, oversized Text and remote Failure', () async {
    var id = 0;
    for (final kind in [
      ConnectStreamKind.response,
      ConnectStreamKind.binary,
      ConnectStreamKind.text,
      ConnectStreamKind.text,
      ConnectStreamKind.failure,
    ]) {
      final s = client.openSocket('/ws');
      await pumpEventQueue();
      accept(++id);
      await s.ready;
      input.add(
        ConnectStreamFrame(
          id: id,
          kind: kind,
          payload: id == 4 ? Uint8List(65537) : Uint8List.fromList([255]),
        ),
      );
      await expectLater(s.stream, emitsInOrder([emitsError(failure), emitsDone]));
      expect(() => s.sink.add('late'), throwsA(failure));
    }
    expect(sent.where((f) => f.kind == ConnectStreamKind.cancel).map((f) => f.id), [1, 2, 3, 4]);
  });

  test('one UTF8 Text per message up to 65536 bytes; bounded outgoing queue', () async {
    final s = client.openSocket('/ws');
    await pumpEventQueue();
    accept(1);
    await s.ready;
    final max = 'é' * 32768;
    expect(() => s.sink.add('${max}x'), throwsA(failure));
    expect(() => s.sink.add([1]), throwsA(failure));
    barrier = Completer();
    for (var i = 0; i < 8; i++) {
      s.sink.add(max);
    }
    expect(() => s.sink.add('overflow'), throwsA(failure));
    await pumpEventQueue();
    expect(sent, hasLength(2));
    barrier!.complete();
    await pumpEventQueue();
    expect(sent.skip(1), hasLength(8));
    expect(sent.skip(1).every((f) => f.payload.length == 65536), isTrue);
    emit(1, ConnectStreamKind.text, max);
    emit(1, ConnectStreamKind.finish);
    expect(await s.stream.single, max);
  });

  test('paused socket has eight buffered messages, overflow does not stall events', () async {
    final a = client.openSocket('/ws');
    final b = client.openSocket(events);
    await pumpEventQueue();
    accept(1);
    accept(2);
    final messages = <dynamic>[];
    final sub = a.stream.listen(messages.add, onError: messages.add)..pause();
    for (var i = 0; i < 9; i++) {
      emit(1, ConnectStreamKind.text, '$i');
    }
    emit(2, ConnectStreamKind.text, 'live');
    emit(2, ConnectStreamKind.finish);
    expect(await b.stream.single, 'live');
    expect(sent.last.kind, ConnectStreamKind.cancel);
    expect(sent.last.id, 1);
    sub.resume();
    await pumpEventQueue();
    expect(messages, [for (var i = 0; i < 8; i++) '$i', failure]);
  });

  test('GET and socket admission share a limit, disconnect fails all pending channels', () async {
    final get = client.get(me);
    final sockets = List.generate(15, (_) => client.openSocket('/ws'));
    expect(() => client.openSocket(events), throwsA(failure));
    await expectLater(client.get(me), throwsA(isA<http.ClientException>()));
    await pumpEventQueue();
    final failed = expectLater(get, throwsA(isA<http.ClientException>()));
    await input.close();
    await failed;
    for (final socket in sockets) {
      await expectLater(socket.ready, throwsA(failure));
    }
    expect(sent, hasLength(16));
  });
}
