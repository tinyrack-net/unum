import 'dart:async';
import 'dart:convert';
import 'dart:typed_data' show BytesBuilder;

import 'package:unum_app/src/connect/stream_wire.dart';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/native_tls.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _Socket implements WebSocketChannel, WebSocketSink {
  final incoming = StreamController<Object?>();
  final sent = <Uint8List>[];
  bool closed = false;
  @override
  Future<void> get ready async {}
  @override
  WebSocketSink get sink => this;
  @override
  Stream<Object?> get stream => incoming.stream;
  @override
  void add(Object? data) => sent.add(data as Uint8List);
  @override
  Future<void> close([int? code, String? reason]) async {
    closed = true;
    unawaited(incoming.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List bytes(List<int> data) => Uint8List.fromList(data);
Map<String, Object> step({bool ready = true, List<int> out = const [], List<int> plain = const []}) => {
  'ready': ready,
  'outbound': bytes(out),
  'plaintext': bytes(plain),
};
Map<String, Object> opened({bool ready = true}) => {
  'id': 'ctx',
  'certificate': bytes([97, 98, 99]),
  ...step(ready: ready, out: [22]),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('net.tinyrack.unum/connect_tls', StandardMethodCodec());
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final pin = 'A' * 43;
  late _Socket socket;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall) handle;
  Iterable<String> methods() => calls.map((c) => c.method);
  Future<NativeTls> open({String? fingerprint, Duration timeout = const Duration(seconds: 2)}) =>
      NativeTls.open(
        socket: socket,
        serverId: 'server',
        serverCertSha256: fingerprint ?? pin,
        create: true,
        timeout: timeout,
      );

  Future<NativeTls> resume() => NativeTls.openSession(
    socket: socket,
    serverId: '11111111-1111-4111-8111-111111111111',
    serverCertSha256: pin,
    accountId: '00000000-0000-4000-8000-000000000001',
    sessionId: '22222222-2222-4222-8222-222222222222',
    deviceFingerprint: 'ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0',
  );

  setUp(() {
    socket = _Socket();
    calls = [];
    handle = (call) async => call.method == 'open' ? opened() : step();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'close') return null;
      return handle(call);
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('push grant is a native operation on the verified handle, not a Dart secret', () async {
    var requested = false;
    handle = (call) async {
      if (call.method == 'openSession') return opened(ready: false);
      if (call.method == 'changeSessionPush') {
        expect(call.arguments, {'id': 'ctx', 'enabled': true});
        requested = true;
        return step(out: [44]);
      }
      if (requested) return {...step(), 'pushResult': 'enabled'};
      return step();
    };
    final connecting = resume();
    await pumpEventQueue();
    socket.incoming.add([1]);
    final tls = await connecting;
    final result = tls.changeSessionPush(true);
    await expectLater(tls.changeSessionPush(false), throwsA(isA<NativeTlsException>()));
    await pumpEventQueue();
    expect(socket.sent.last, [44]);
    socket.incoming.add([2]);
    expect(await result, 'enabled');
    expect(tls.closing, isFalse);
    await tls.close();
  });
  test('pairing cannot submit a session push control', () async {
    final tls = await open();
    await expectLater(tls.changeSessionPush(true), throwsA(isA<NativeTlsException>()));
    expect(methods(), ['open']);
    await tls.close();
  });
  test('approved TLS channel carries only framed reads and preserves split responses', () async {
    final origin = Uri.parse('https://core.invalid');
    final decoder = ConnectStreamDecoder();
    var approved = false;
    final sent = Completer<ConnectStreamFrame>();
    handle = (call) async {
      if (call.method == 'openSession') return opened(ready: false);
      if (call.method == 'write') {
        sent.complete(decoder.feed(call.arguments['data'] as Uint8List).single);
        return step(out: [24]);
      }
      if (!approved) {
        approved = true;
        return step();
      }
      return step(plain: call.arguments['data'] as Uint8List);
    };
    final connecting = resume();
    await pumpEventQueue();
    socket.incoming.add([23]);
    final tls = await connecting;
    final client = tls.reads(origin);
    final request = client.get(origin.resolve('/api/me'));
    final openFrame = await sent.future;
    expect(openFrame.kind, ConnectStreamKind.open);
    expect(jsonDecode(utf8.decode(openFrame.payload)), {'path': '/api/me'});
    final data = BytesBuilder();
    void add(ConnectStreamKind kind, String contents) {
      data.add(ConnectStreamFrame(kind: kind, id: openFrame.id, payload: utf8.encode(contents)).encode());
    }

    add(ConnectStreamKind.response, '{"status":200,"content_length":2}');
    add(ConnectStreamKind.data, '{}');
    add(ConnectStreamKind.finish, '');
    final incoming = data.takeBytes();
    socket.incoming.add(incoming.sublist(0, 5));
    socket.incoming.add(incoming.sublist(5));
    expect((await request).body, '{}');
    client.close();
    await tls.close();
    expect(socket.closed, isTrue);
  });

  test('restores only a confirmed native binding without sending secrets to Dart', () async {
    handle = (call) async => call.method == 'openSession' ? opened(ready: false) : step();
    var ready = false;
    final pending = resume().then((session) {
      ready = true;
      return session;
    });
    await pumpEventQueue();
    expect(ready, isFalse);
    expect(calls.single.method, 'openSession');
    expect(
      (calls.single.arguments as Map).keys,
      unorderedEquals(['serverId', 'serverCertSha256', 'accountId', 'sessionId']),
    );
    socket.incoming.add([23]);
    final tls = await pending;
    await expectLater(tls.acceptStored('id', 'owner'), throwsA(isA<NativeTlsException>()));
    await expectLater(tls.write(bytes([0])), throwsA(isA<NativeTlsException>()));
    await tls.close();
    expect(methods(), ['openSession', 'receive', 'close']);
  });

  for (final entry in {
    'connect_session_rejected': NativeSessionFailure.rejected,
    'connect_session_unavailable': NativeSessionFailure.unavailable,
  }.entries) {
    test('only native receive can signal ${entry.key}', () async {
      handle = (call) async {
        if (call.method == 'openSession') return opened(ready: false);
        throw PlatformException(code: entry.key, message: 'private diagnostic');
      };
      final failure = expectLater(resume(), throwsA(entry.value));
      await pumpEventQueue();
      socket.incoming.add([23]);
      await failure;
      await pumpEventQueue();
      expect(methods(), ['openSession', 'receive', 'close']);
    });
  }

  test('connection error cannot forge a session rejection', () async {
    handle = (_) async => opened(ready: false);
    final failure = expectLater(resume(), throwsA(isA<NativeTlsException>()));
    await pumpEventQueue();
    socket.incoming.addError(PlatformException(code: 'connect_session_rejected'));
    await failure;
    await pumpEventQueue();
    expect(methods(), ['openSession', 'close']);
  });

  for (final badLeaf in [true, false]) {
    test('session refuses ${badLeaf ? 'wrong leaf' : 'premature ready'} without pairing fallback', () async {
      handle = (call) async => {
        ...opened(ready: !badLeaf),
        if (badLeaf) 'certificate': bytes([1]),
      };
      await expectLater(resume(), throwsA(isA<NativeTlsException>()));
      await pumpEventQueue();
      expect(socket.sent, isEmpty);
      expect(methods(), ['openSession', 'close']);
    });
  }

  test('DER first, no session before ready, TLS bytes only on the socket', () async {
    handle = (call) async => switch (call.method) {
      'open' => opened(ready: false),
      'receive' => step(out: [20], plain: [1]),
      'write' => step(out: [23], plain: [2]),
      _ => throw StateError('unexpected'),
    };
    var ready = false;
    final opening = open().then((tls) {
      ready = true;
      return tls;
    });
    await pumpEventQueue();
    expect(ready, isFalse);
    expect(calls.single.arguments, {'serverId': 'server', 'serverCertSha256': pin, 'create': true});
    expect(socket.sent, [
      [97, 98, 99],
      [22],
    ]);
    socket.incoming.add([9]);
    final tls = await opening;
    expect(tls.deviceFingerprint, 'ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0');
    final output = tls.plaintext.toList();
    await tls.write(bytes([99]));
    await tls.close();
    await tls.close();
    expect(await output, [
      [1],
      [2],
    ]);
    expect(socket.sent, [
      [97, 98, 99],
      [22],
      [20],
      [23],
    ]);
    expect(methods(), ['open', 'receive', 'write', 'close']);
    expect(calls[1].arguments, {
      'id': 'ctx',
      'data': [9],
    });
    expect(calls[2].arguments, {
      'id': 'ctx',
      'data': [99],
    });
    expect(calls.last.arguments, {'id': 'ctx'});
    expect(socket.closed, isTrue);
    expect(socket.incoming.hasListener, isFalse);
    await expectLater(tls.write(bytes([1])), throwsA(isA<NativeTlsException>()));
  });

  test('receive and writes run in order with snapshotted buffers', () async {
    final tls = await open();
    final gate = Completer<Object?>();
    handle = (call) async => call.method == 'receive' ? await gate.future : step();
    socket.incoming.add(bytes([8]));
    await pumpEventQueue();
    final data = bytes([1]);
    final first = tls.write(data);
    data[0] = 2;
    final second = tls.write(data);
    await pumpEventQueue();
    expect(methods(), ['open', 'receive']);
    gate.complete(step());
    await Future.wait([first, second]);
    expect(methods(), ['open', 'receive', 'write', 'write']);
    expect(calls[2].arguments['data'], [1]);
    expect(calls[3].arguments['data'], [2]);
    await tls.close();
  });

  test('accept uses live context once and close waits for in-flight acceptance', () async {
    final tls = await open();
    final gate = Completer<Object?>();
    handle = (_) => gate.future;
    final accepted = tls.acceptStored('session', 'account');
    await pumpEventQueue();
    final closing = tls.close();
    await pumpEventQueue();
    expect(methods(), ['open', 'acceptStored']);
    expect(calls.last.arguments, {'id': 'ctx', 'sessionId': 'session', 'accountId': 'account'});
    gate.complete(true);
    expect(await accepted, isTrue);
    await closing;
    await expectLater(tls.acceptStored('other', 'account'), throwsA(isA<NativeTlsException>()));
    await tls.forgetAccepted();
    await tls.forgetAccepted();
    expect(methods(), ['open', 'acceptStored', 'close', 'forgetDevice']);
    expect(calls.last.arguments, {'serverId': 'server', 'serverCertSha256': pin, 'sessionId': 'session'});
  });

  test('normal acceptance survives peer EOF and is retained on close', () async {
    final tls = await open();
    final gate = Completer<Object?>();
    handle = (_) => gate.future;
    final accepted = tls.acceptStored('session', 'account');
    unawaited(socket.incoming.close());
    await pumpEventQueue();
    expect(socket.closed, isFalse);
    gate.complete(true);
    expect(await accepted, isTrue);
    await tls.close();
    expect(methods(), ['open', 'acceptStored', 'close']);
  });

  test('only boolean true transfers ownership; native errors are redacted', () async {
    for (final value in [false, null, 'true', 1, PlatformException(code: 'private diagnostics')]) {
      socket = _Socket();
      handle = (_) async => opened();
      final tls = await open();
      handle = (_) async => value is PlatformException ? throw value : value;
      final accepted = tls.acceptStored('session', 'account');
      if (value is PlatformException) {
        await expectLater(accepted, throwsA(isA<NativeTlsException>()));
      } else {
        expect(await accepted, isFalse);
      }
      await tls.close();
      await tls.forgetAccepted();
    }
    expect(methods(), isNot(contains('forgetDevice')));
  });

  test('reject padded or noncanonical pins before native open', () async {
    for (final invalid in ['$pin=', '${'A' * 42}B']) {
      socket = _Socket();
      await expectLater(open(fingerprint: invalid), throwsA(isA<NativeTlsException>()));
      expect(socket.closed, isTrue);
    }
    expect(calls, isEmpty);
  });

  test('unauthenticated plaintext closes even a partially opened context', () async {
    handle = (_) async => {
      ...opened(ready: false),
      'plaintext': bytes([1]),
    };
    await expectLater(open(), throwsA(isA<NativeTlsException>()));
    await pumpEventQueue();
    expect(socket.sent, isEmpty);
    expect(methods(), ['open', 'close']);
  });

  test('text frames are terminal and never forwarded', () async {
    final tls = await open();
    final ended = expectLater(
      tls.plaintext,
      emitsInOrder([emitsError(isA<NativeTlsException>()), emitsDone]),
    );
    socket.incoming.add('not binary');
    await ended;
    await tls.close();
    expect(methods(), ['open', 'close']);
  });

  test('native failure is redacted and queued writes cannot run', () async {
    final tls = await open();
    handle = (_) async => throw PlatformException(code: 'private diagnostics');
    final ended = expectLater(tls.plaintext, emitsError(isA<NativeTlsException>()));
    await Future.wait([
      for (var i = 0; i < 2; i++) expectLater(tls.write(bytes([i])), throwsA(isA<NativeTlsException>())),
    ]);
    await ended;
    await tls.close();
    expect(methods(), ['open', 'write', 'close']);
  });

  testWidgets('timed out open releases late context without sending DER', (tester) async {
    final lateOpen = Completer<Object?>();
    handle = (_) => lateOpen.future;
    final failure = expectLater(open(), throwsA(isA<TimeoutException>()));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await failure;
    expect(socket.closed, isTrue);
    lateOpen.complete(opened());
    await tester.pump();
    expect(socket.sent, isEmpty);
    expect(methods(), ['open', 'close']);
  });
  test('write timeout closes transport and serializes release after late reply', () async {
    final tls = await open(timeout: const Duration(milliseconds: 250));
    final gate = Completer<Object?>();
    handle = (_) => gate.future;
    final ended = expectLater(tls.plaintext, emitsInOrder([emitsError(isA<TimeoutException>()), emitsDone]));
    final failure = expectLater(tls.write(bytes([1])), throwsA(isA<TimeoutException>()));
    await pumpEventQueue();

    await failure;
    await ended;
    expect(socket.closed, isTrue);
    expect(methods(), ['open', 'write']);
    gate.complete(step(out: [99]));
    await pumpEventQueue();
    await tls.close();
    expect(methods(), ['open', 'write', 'close']);
    expect(socket.sent, [
      [97, 98, 99],
      [22],
    ]);
  });
}
