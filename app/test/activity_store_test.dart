import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/notifications/platform.dart';

class _Alerts implements SystemAlerts {
  @override
  bool supported = true;
  @override
  bool focused = false;
  final sent = <String>[];
  final closed = <String>[];
  void Function()? click;
  @override
  Future<void> show({
    required String id,
    required String title,
    required String body,
    required void Function() onClick,
  }) async {
    sent.add(title);
    click = onClick;
  }

  @override
  Future<void> dismiss(String id) async {
    closed.add(id);
  }

  @override
  void dispose() {}
  @override
  Future<bool> requestPermission() async => true;
}

void main() {
  late ActivityStore feed;
  late _Alerts alerts;
  Map<String, dynamic> item(int revision, {String state = 'idle', int read = 0}) => {
    'id': 'a',
    'state': state,
    'revision': revision,
    'read_seq': read,
    'result_seq': revision,
  };
  void snapshot(int rev) => feed.accept({
    'type': 'snapshot',
    'activities': [item(rev)],
  });
  void change(int rev, String? kind, {int elapsed = 10000, int read = 0}) => feed.accept({
    'type': 'changed',
    'activity': item(rev, state: kind == 'waiting' ? 'waiting' : 'idle', read: read),
    'notify': kind,
    'elapsed_ms': elapsed,
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({'alerts.enabled': true});
    alerts = _Alerts();
    feed = ActivityStore(systemAlerts: alerts)..titleFor = (_) => 'Chat';
    await feed.preferences.load();
  });
  tearDown(() => feed.dispose());
  test('snapshot, foreground, duplicate, stale and unsupported events never alert', () {
    snapshot(1);
    expect(feed['a']!.unread, isTrue);
    alerts.focused = true;
    change(2, 'completed');
    change(3, 'waiting');
    change(4, 'failed');
    alerts.focused = false;
    change(4, 'failed');
    change(3, 'waiting');
    alerts.supported = false;
    change(5, 'completed');
    expect(alerts.sent, isEmpty);
    expect(feed['a']!.resultSeq, 5);
  });
  test('threshold only gates completion; privacy and click routing', () async {
    snapshot(0);
    change(1, 'completed', elapsed: 9999);
    expect(alerts.sent, isEmpty);
    change(2, 'completed');
    change(2, 'completed');
    expect(alerts.sent, ['Chat']);
    String? opened;
    feed.open = (id) => opened = id;
    alerts.click!();
    expect(opened, 'a');
    await feed.preferences.setShowTitle(false);
    change(3, 'waiting', elapsed: 1);
    change(4, 'failed', elapsed: 1);
    expect(alerts.sent, ['Chat', 'Unum', 'Unum']);
    await feed.preferences.setEnabled(false);
    change(5, 'completed');
    expect(alerts.sent, hasLength(3));
  });
  test('read from another device dismisses, reconnect never replays', () {
    snapshot(0);
    change(1, 'completed');
    change(2, null, read: 2);
    expect(alerts.closed, ['a']);
    expect(feed['a'], isNull);
    snapshot(3);
    change(3, 'completed');
    expect(alerts.sent, hasLength(1));
    feed.accept({'type': 'removed', 'id': 'a'});
    expect(feed.all, isEmpty);
  });
  test('reconnect replaces old badges without alerts', () {
    snapshot(1);
    feed.accept({
      'type': 'snapshot',
      'activities': [
        {...item(2), 'id': 'b'},
      ],
    });
    expect(feed['a'], isNull);
    expect(feed['b']!.resultSeq, 2);
    expect(alerts.sent, isEmpty);
  });
}
