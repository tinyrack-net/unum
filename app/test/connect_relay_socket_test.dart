import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/native_tls.dart';
import 'package:unum_app/src/connect/pair_socket_io.dart';
import 'package:unum_app/src/connect/relay_socket_io.dart';
import 'package:unum_app/src/connect/session_socket_io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const bridge = MethodChannel('net.tinyrack.unum/connect_tls');
  final StoredPair pair = (
    serverId: '11111111-1111-4111-8111-111111111111',
    serverCertSha256: 'A' * 43,
    accountId: '00000000-0000-4000-8000-000000000001',
    sessionId: '22222222-2222-4222-8222-222222222222',
    deviceFingerprint: 'ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0',
  );
  final factory = RelaySessionFactory(pair);
  final calls = <MethodCall>[];
  late Completer<Uint8List?> read;
  late Completer<String> opened;
  String? reject;
  setUp(() {
    calls.clear();
    reject = null;
    read = Completer();
    opened = Completer();
    messenger.setMockMethodCallHandler(bridge, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'openRelay':
          return opened.future;
        case 'openSession':
          return {
            'id': 'tls',
            'certificate': Uint8List.fromList([97, 98, 99]),
            'ready': false,
            'outbound': Uint8List.fromList([22]),
            'plaintext': Uint8List(0),
          };
        case 'readRelay':
          return read.future;
        case 'writeRelay':
          return null;
        case 'receive':
          read = Completer();
          if (reject != null) throw PlatformException(code: reject!, message: 'private diagnostic');
          return {'ready': true, 'outbound': Uint8List(0), 'plaintext': Uint8List(0)};
        case 'close':
        case 'closeRelay':
          return null;
        default:
          throw StateError('unexpected method');
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(bridge, null));
  test('ordered binary bridge never accepts an outer socket as a signed-in session', () async {
    var finished = false;
    final opening = factory.open().done.then((s) {
      finished = true;
      return s;
    });
    opened.complete('outer');
    await pumpEventQueue();
    expect(finished, isFalse);
    expect(calls.first.method, 'openRelay');
    expect(
      (calls.first.arguments as Map).keys,
      unorderedEquals(['serverId', 'serverCertSha256', 'accountId', 'sessionId']),
    );
    expect(calls.where((c) => c.method == 'writeRelay').map((c) => c.arguments['data']), [
      [97, 98, 99],
      [22],
    ]);
    read.complete(Uint8List.fromList([23]));
    final session = await opening;
    await session.close();
    expect(calls.where((c) => c.method == 'closeRelay').length, 1);
    expect(calls.where((c) => c.method == 'close').length, 1);
  });
  test('cancellation retires a late socket before TLS starts', () async {
    final attempt = factory.open();
    final failed = expectLater(attempt.done, throwsA(SessionSocketFailure.cancelled));
    attempt.cancel();
    attempt.cancel();
    opened.complete('late');
    await failed;
    await pumpEventQueue();
    expect(calls.map((c) => c.method), ['openRelay', 'closeRelay']);
  });
  for (final bad in [null, Uint8List(0), Uint8List(65537)]) {
    test('invalid relay frame or EOF before approval: ${bad?.length}', () async {
      final failed = expectLater(factory.open().done, throwsA(SessionSocketFailure.transport));
      opened.complete('outer');
      await pumpEventQueue();
      read.complete(bad);
      await failed;
      await pumpEventQueue();
      expect(calls.where((c) => c.method == 'closeRelay').length, 1);
    });
  }
  test('verified session rejection is not a network failure', () async {
    reject = 'connect_session_rejected';
    final failed = expectLater(factory.open().done, throwsA(NativeSessionFailure.rejected));
    opened.complete('outer');
    await pumpEventQueue();
    read.complete(Uint8List.fromList([23]));
    await failed;
  });
}
