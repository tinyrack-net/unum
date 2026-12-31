import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/push_event.dart';

void main() {
  const frame = <String, dynamic>{
    'v': 1,
    'event_id': '12345678-1234-4234-8234-123456789abc',
    'server_id': '12345678-1234-4234-8234-123456789abd',
    'account_id': '00000000-0000-4000-8000-000000000001',
    'session_id': '12345678-1234-4234-8234-123456789abe',
    'conversation_id': '12345678-1234-4234-8234-123456789abf',
    'revision': 3,
    'event': 'waiting',
    'issued_at': 1700000000,
    'expires_at': 1700000060,
  };

  test('push event metadata matches the server with or without elapsed_ms', () {
    expect(ConnectPushEvent.fromJson(frame).toJson(), frame);
    for (final type in ['completed', 'failed', 'waiting']) {
      final data = {...frame, 'event': type, 'elapsed_ms': 12000};
      expect(ConnectPushEvent.fromJson(data).toJson(), data);
    }
  });

  test('rejects unknown content and malformed scope without echoing input', () {
    for (final patch in <Map<String, dynamic>>[
      {'title': 'private-fixture'},
      {'event_id': '00000000-0000-0000-0000-000000000000'},
      {'account_id': null},
      {'session_id': 'private-fixture'},
      {'event': 'running'},
      {'elapsed_ms': -1},
      {'revision': 1.5},
      {'v': 2},
      {'expires_at': frame['issued_at']},
    ]) {
      expect(
        () => ConnectPushEvent.fromJson({...frame, ...patch}),
        throwsA(
          isA<FormatException>().having((e) => e.toString(), 'message', isNot(contains('private-fixture'))),
        ),
      );
    }
  });
}
