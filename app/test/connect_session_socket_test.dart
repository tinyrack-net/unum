import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/native_tls.dart';
import 'package:unum_app/src/connect/pair_socket_io.dart';
import 'package:unum_app/src/connect/session_socket_io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

class _Socket extends Fake implements WebSocketChannel, WebSocketSink {
  final input = StreamController<Object>();
  final sent = <Object?>[];
  bool closed = false;
  @override
  Future<void> get ready async {}
  @override
  WebSocketSink get sink => this;
  @override
  Stream<Object> get stream => input.stream;
  @override
  void add(Object? value) => sent.add(value);
  @override
  Future<void> close([int? code, String? reason]) async {
    closed = true;
  }
}

class _Request extends Fake implements HttpClientRequest {
  @override
  bool followRedirects = true;
}

class _Http extends Fake implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async => _Request();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('net.tinyrack.unum/connect_tls');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const origin = 'https://example.test:8443';
  final pair = (
    serverId: '11111111-1111-4111-8111-111111111111',
    accountId: '00000000-0000-4000-8000-000000000001',
    sessionId: '22222222-2222-4222-8222-222222222222',
    serverCertSha256: 'A' * 43,
    deviceFingerprint: 'ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0',
  );
  late _Socket socket;
  late Completer<WebSocketChannel> dial;
  late List<Uri> endpoints;
  late List<MethodCall> calls;
  late int aborted;
  late bool wrongDevice;
  SessionSocketFactory factory([String url = origin]) =>
      SessionSocketFactory.test((directOrigin: url, pair: pair), (uri) {
        endpoints.add(uri);
        return (
          ready: dial.future,
          abort: () {
            aborted++;
          },
        );
      });
  setUp(() {
    socket = _Socket();
    dial = Completer<WebSocketChannel>();
    endpoints = [];
    calls = [];
    aborted = 0;
    wrongDevice = false;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'close') return null;
      return {
        if (call.method == 'openSession') ...{
          'id': 'ctx',
          'certificate': Uint8List.fromList(wrongDevice ? [1] : [97, 98, 99]),
        },
        'ready': call.method == 'receive',
        'outbound': Uint8List(0),
        'plaintext': Uint8List(0),
      };
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('only the fixed direct route; pinned native acknowledgement transfers ownership', () async {
    final op = factory().open();
    dial.complete(socket);
    await pumpEventQueue();
    expect(endpoints.single.toString(), 'wss://example.test:8443/connect/v1/session');
    expect(calls.single.method, 'openSession');
    expect(calls.single.arguments, {
      'serverId': pair.serverId,
      'serverCertSha256': pair.serverCertSha256,
      'accountId': pair.accountId,
      'sessionId': pair.sessionId,
    });
    socket.input.add([23]);
    final session = await op.done;
    op.cancel();
    expect(session.deviceFingerprint, pair.deviceFingerprint);
    expect(socket.closed, isFalse);
    await session.close();
    expect(calls.map((c) => c.method), ['openSession', 'receive', 'close']);
  });
  test('reject URL tricks, token material and multiple origins before dialing', () {
    for (final url in [
      'http://example.test',
      'wss://example.test',
      '$origin?',
      '$origin?token=x',
      '$origin#x',
      '$origin/token',
      '$origin/a/..',
      '$origin//other.test',
      'https://user@example.test',
      'https://example.test@other.test',
      '$origin,https://other.test',
      'https://${pair.sessionId}.test',
      'https://127.1',
      'https://example.test:0',
    ]) {
      expect(() => factory(url), throwsA(SessionSocketFailure.invalidRegistration));
    }
    expect(endpoints, isEmpty);
  });
  test('shared upgrade disables redirects and refuses a second origin', () async {
    final http = singleUpgrade(_Http());
    final request = await http.openUrl('GET', Uri.parse('$origin/connect/v1/session'));
    expect(request.followRedirects, isFalse);
    await expectLater(http.openUrl('GET', Uri.https('other.test')), throwsA(anything));
  });
  test('wrong device certificate never reaches the socket', () async {
    wrongDevice = true;
    dial.complete(socket);
    await expectLater(factory().open().done, throwsA(SessionSocketFailure.transport));
    await pumpEventQueue();
    expect(socket.sent, isEmpty);
    expect(calls.map((c) => c.method), ['openSession', 'close']);
  });
  test('dial failure cannot assert authenticated revocation or trigger fallback', () async {
    final op = factory().open();
    dial.completeError(NativeSessionFailure.rejected);
    await expectLater(op.done, throwsA(SessionSocketFailure.transport));
    expect(endpoints, hasLength(1));
    expect(calls, isEmpty);
  });
  for (final cancel in [false, true]) {
    test('${cancel ? 'cancel' : 'timeout'} aborts dial and closes late socket', () async {
      final op = factory().open(timeout: Duration(milliseconds: cancel ? 1000 : 1));
      final failure = expectLater(
        op.done,
        throwsA(cancel ? SessionSocketFailure.cancelled : SessionSocketFailure.timeout),
      );
      if (cancel) op.cancel();
      await failure;
      op.cancel();
      dial.complete(socket);
      await pumpEventQueue();
      expect(aborted, 1);
      expect(socket.closed, isTrue);
      expect(calls, isEmpty);
    });
  }
  test('late native success after cancellation releases the context', () async {
    final op = factory().open();
    dial.complete(socket);
    await pumpEventQueue();
    op.cancel();
    await expectLater(op.done, throwsA(SessionSocketFailure.cancelled));
    expect(socket.closed, isTrue);
    socket.input.add([23]);
    await pumpEventQueue();
    expect(calls.map((c) => c.method), ['openSession', 'receive', 'close']);
  });
}
