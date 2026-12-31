import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/connect/push_event.dart';
import 'package:unum_app/src/connect/push_policy.dart';
import 'package:unum_app/src/core_client.dart' show ConversationActivity;
import 'package:unum_app/src/notifications/preferences.dart';

const session = (
  serverId: '12345678-1234-4234-8234-123456789abc',
  accountId: '12345678-1234-4234-8234-123456789abd',
  sessionId: '12345678-1234-4234-8234-123456789abe',
  deviceId: 'local',
  expiresAt: 200,
);
const id = '12345678-1234-4234-8234-123456789abf';
ConnectPushEvent event([Map<String, dynamic> patch = const {}]) => ConnectPushEvent.fromJson({
  'v': 1,
  'event_id': '12345678-1234-4234-8234-123456789abb',
  'server_id': session.serverId,
  'session_id': session.sessionId,
  'account_id': session.accountId,
  'conversation_id': id,
  'revision': 3,
  'event': 'completed',
  'elapsed_ms': 10000,
  'issued_at': 100,
  'expires_at': 160,
  ...patch,
});
const completed = ConversationActivity(id: id, revision: 3, resultSeq: 1, outcome: 'completed');

void main() {
  late AlertPreferences prefs;
  late ConnectPushPolicy policy;
  late ConnectPushSession? current;
  late ConnectPushSnapshot? snapshot;
  late bool consent, foreground;
  late String device;
  late int now, reads;
  void Function()? onRead;
  setUp(() async {
    SharedPreferences.setMockInitialValues({'alerts.enabled': true, 'alerts.showTitle': true});
    prefs = AlertPreferences();
    await prefs.load();
    addTearDown(prefs.dispose);
    current = session;
    snapshot = (session: session, activities: [completed]);
    consent = true;
    foreground = false;
    device = 'local';
    now = 100;
    reads = 0;
    onRead = null;
    policy = ConnectPushPolicy(
      preferences: prefs,
      hasConsent: () => consent,
      currentSession: () => current,
      localDeviceId: () => device,
      isForeground: () => foreground,
      nowSeconds: () => now,
      refreshAuthenticated: () async {
        reads++;
        onRead?.call();
        return snapshot;
      },
    );
  });
  test('concurrent deliveries and click/resume share a single fresh open', () async {
    final first = policy.receive(event());
    expect(await policy.receive(event()), isNull);
    final alert = (await first)!;
    expect(alert.kind, ConnectPushKind.completed);
    foreground = true;
    expect(await Future.wait([alert.consume(), alert.consume()]), [id, null]);
    expect(reads, 2);
  });
  test('local checks precede refresh', () async {
    Future<void> blocked() async => expect(await policy.receive(event()), isNull);
    consent = false;
    await blocked();
    consent = true;
    current = null;
    await blocked();
    current = session;
    device = 'other';
    await blocked();
    device = 'local';
    now = 99;
    await blocked();
    now = 160;
    await blocked();
    now = 100;
    for (final key in ['server_id', 'account_id', 'session_id']) {
      expect(await policy.receive(event({key: id})), isNull);
    }
    now = 200;
    expect(await policy.receive(event({'expires_at': 210})), isNull);
    now = 100;
    await prefs.setEnabled(false);
    await blocked();
    await prefs.setEnabled(true);
    await prefs.setCompleted(false);
    await blocked();
    await prefs.setFailed(false);
    expect(await policy.receive(event({'event': 'failed'})), isNull);
    await prefs.setWaiting(false);
    expect(await policy.receive(event({'event': 'waiting'})), isNull);
    expect(reads, 0);
  });
  test('minimum duration applies to completed only', () async {
    for (final elapsed in [null, 9999]) {
      expect(await policy.receive(event({'elapsed_ms': elapsed})), isNull);
    }
    expect(reads, 0);
    expect(await policy.receive(event()), isNotNull);
  });
  for (final type in ['waiting', 'failed']) {
    test('$type does not require duration; waiting needs no unread result', () async {
      snapshot = (
        session: session,
        activities: [
          type == 'waiting'
              ? const ConversationActivity(id: id, revision: 3, state: 'waiting')
              : const ConversationActivity(id: id, revision: 3, outcome: 'failed', resultSeq: 1),
        ],
      );
      final alert = await policy.receive(event({'event': type, 'elapsed_ms': null}));
      expect(alert!.kind.name, type);
      snapshot = (session: session, activities: [completed]);
      expect(await alert.consume(), isNull);
    });
  }
  test('foreground claims the event even across background transition', () async {
    foreground = true;
    expect(await policy.receive(event()), isNull);
    foreground = false;
    expect(await policy.receive(event()), isNull);
    expect(reads, 0);
  });
  test('focus gained during refresh suppresses display', () async {
    onRead = () => foreground = true;
    expect(await policy.receive(event()), isNull);
  });
  for (final entry in <String, ConversationActivity>{
    'other conversation': ConversationActivity(
      id: session.accountId,
      revision: 3,
      resultSeq: 1,
      outcome: 'completed',
    ),
    'running': const ConversationActivity(
      id: id,
      revision: 3,
      state: 'running',
      resultSeq: 1,
      outcome: 'completed',
    ),
    'read': const ConversationActivity(id: id, revision: 3, resultSeq: 1, readSeq: 1, outcome: 'completed'),
    'older': const ConversationActivity(id: id, revision: 2, resultSeq: 1, outcome: 'completed'),
    'newer': const ConversationActivity(id: id, revision: 4, resultSeq: 1, outcome: 'completed'),
    'failed': const ConversationActivity(id: id, revision: 3, resultSeq: 1, outcome: 'failed'),
  }.entries) {
    test('rejects ${entry.key} on fresh lookup', () async {
      final alert = (await policy.receive(event()))!;
      snapshot = (session: session, activities: [entry.value]);
      expect(await alert.consume(), isNull);
    });
  }
  test('rejects another authenticated device at delivery', () async {
    snapshot = (
      session: (
        serverId: session.serverId,
        accountId: session.accountId,
        sessionId: session.sessionId,
        deviceId: 'other',
        expiresAt: 200,
      ),
      activities: [completed],
    );
    expect(await policy.receive(event()), isNull);
  });
  for (final change in <String, void Function()>{
    'logout': () => current = null,
    'expiry': () => now = 160,
    'revocation': () => consent = false,
    'unavailable': () => snapshot = null,
    'error': () => throw StateError('mock'),
  }.entries) {
    test('${change.key} during open consumes action without routing', () async {
      final alert = (await policy.receive(event()))!;
      onRead = change.value;
      expect(await alert.consume(), isNull);
      onRead = null;
      expect(await alert.consume(), isNull);
      expect(reads, 2);
    });
  }
}
