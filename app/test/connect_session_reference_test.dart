import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/session_reference_io.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('net.tinyrack.unum/connect_tls');
  final stored = <String, Object?>{
    'serverId': '11111111-1111-4111-8111-111111111111',
    'accountId': '00000000-0000-4000-8000-000000000001',
    'sessionId': '22222222-2222-4222-8222-222222222222',
    'serverCertSha256': 'A' * 43,
    'deviceFingerprint': 'B' * 42 + 'A',
    'directOrigin': null,
    'remote': true,
  };
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));
  test('remote-only handle roundtrip does not expose bearer credentials', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'restoreSession' => stored,
        'rememberSession' => true,
        _ => null,
      };
    });
    final ref = (await SessionReference.restore())!;
    expect(ref.remote, isTrue);
    expect(ref.directOrigin, isNull);
    expect(await ref.remember(), isTrue);
    await ref.clear();
    expect(calls.map((c) => c.method), ['restoreSession', 'rememberSession', 'clearSession']);
    expect(calls[1].arguments, stored);
    expect(
      (calls.last.arguments as Map).keys,
      unorderedEquals(['serverId', 'serverCertSha256', 'accountId', 'sessionId']),
    );
  });
  test('rejects extra secrets, empty routes and altered registration origins', () async {
    for (final patch in <Map<String, Object?>>[
      {'remote': false},
      {'token': 'synthetic'},
      {'directOrigin': 'http://host.invalid'},
      {'directOrigin': 'https://host.invalid/?query'},
      {'deviceFingerprint': 'x'},
    ]) {
      messenger.setMockMethodCallHandler(channel, (_) async => {...stored, ...patch});
      await expectLater(SessionReference.restore(), throwsA(anything));
    }
  });
}
