import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/activity.dart';

void main() {
  const tick = Duration(milliseconds: 150);
  late ActivityStore feed;
  final reads = <(bool, bool)>[];
  void frame(int p, int c, {String instance = 'a', String type = 'resources_changed'}) => feed.accept({
    'type': type,
    'activities': <dynamic>[],
    'resources': {'instance_id': instance, 'projects': p, 'conversations': c},
  });
  setUp(() {
    reads.clear();
    feed = ActivityStore();
    feed.resources.reload = (p, c, current) async {
      reads.add((p, c));
      return true;
    };
  });
  tearDown(() => feed.dispose());

  testWidgets('only contiguous scoped file events can skip other galleries', (t) async {
    void send(int revision, [String? conversation]) => feed.accept({
      'type': revision == 0 ? 'snapshot' : 'resources_changed',
      'activities': [],
      'resources': {
        'instance_id': 'a',
        'projects': 0,
        'conversations': 0,
        'collections': {'files': revision},
        'file_conversation': ?conversation,
      },
    });
    send(0);
    send(1, 'one');
    expect(feed.resources.changes.value, {'files', 'gallery:one'});
    send(3, 'two');
    expect(feed.resources.changes.value, {'files', 'gallery'});
    send(4);
    expect(feed.resources.changes.value, {'files', 'gallery'});
    await t.pump(tick);
  });

  testWidgets('collection-only change repairs via heartbeat without sidebar reads', (tester) async {
    void update(String type, int n, {String id = 'a'}) => feed.accept({
      'type': type,
      'activities': [],
      'resources': {
        'instance_id': id,
        'projects': 1,
        'conversations': 1,
        'collections': {'notes': n, 'files': 0},
      },
    });
    final observed = <Set<String>>[];
    feed.resources.changes.addListener(() => observed.add(feed.resources.changes.value));
    update('snapshot', 1);
    await tester.pump(tick);
    update('heartbeat', 3);
    update('resources_changed', 2);
    feed.resources.disconnect();
    update('snapshot', 3);
    await tester.pump(tick);
    expect(observed, hasLength(2));
    expect(observed.last, {'notes'});
    expect(reads, hasLength(1));
    update('snapshot', 0, id: 'b');
    await tester.pump(tick);
    expect(observed.last, containsAll(['files', 'notes']));
    expect(reads, hasLength(2));
  });

  testWidgets('heartbeat repairs misses; stale, duplicate and burst events coalesce', (tester) async {
    frame(2, 3, type: 'snapshot');
    await tester.pump(tick);
    frame(2, 3);
    frame(1, 2);
    await tester.pump(tick);
    expect(reads, [(true, true)]);
    frame(7, 3, type: 'heartbeat');
    frame(6, 3);
    await tester.pump(tick);
    for (var i = 4; i < 100; i++) {
      frame(7, i);
    }
    await tester.pump(tick);
    frame(0, 0, type: 'snapshot', instance: 'b');
    await tester.pump(tick);
    expect(reads, [(true, true), (true, false), (false, true), (true, true)]);
  });

  testWidgets('a read cannot acknowledge newer changes or a failed retry', (tester) async {
    final first = Completer<bool>();
    feed.resources.reload = (p, c, current) async {
      reads.add((p, c));
      if (reads.length == 1) return first.future;
      return reads.length > 2;
    };
    frame(0, 0, type: 'snapshot');
    await tester.pump(tick);
    frame(1, 0);
    await tester.pump(tick);
    expect(reads, hasLength(1));
    first.complete(true);
    await tester.pump();
    await tester.pump(tick);
    expect(feed.resources.caughtUp, isFalse);
    await tester.pump(const Duration(seconds: 2));
    expect(feed.resources.caughtUp, isTrue);
    expect(reads, [(true, true), (true, false), (true, false)]);
  });

  testWidgets('100 reconnects reject late completions, then reuse the applied snapshot', (tester) async {
    final stale = Completer<void>();
    var commits = 0;
    feed.resources.reload = (p, c, current) async {
      reads.add((p, c));
      if (reads.length <= 100) await stale.future;
      if (!current()) return false;
      commits++;
      return true;
    };
    for (int i = 0; i <= 100; i++) {
      feed.resources.disconnect();
      frame(i, i, type: 'snapshot');
      await tester.pump(tick);
    }
    stale.complete();
    await tester.pump();
    expect(commits, 1);
    feed.resources.disconnect();
    frame(100, 100, type: 'snapshot');
    await tester.pump(tick);
    expect(reads, hasLength(101));
    feed.resources.disconnect(reset: true);
    frame(100, 100, type: 'snapshot');
    await tester.pump(tick);
    expect(commits, 2);
  });
}
