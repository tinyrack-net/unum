import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/schedules_page.dart';
import 'package:unum_app/src/session.dart';

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    activity.resources.reload = null;
  }
  @override
  final _Api api = _Api();
}

class _Api implements CoreApi {
  final offsets = <int>[];
  int writes = 0;
  bool overlap = false;
  @override
  Future<void> changeSchedule(ScheduledTask task, String operation, [ScheduleJson? definition]) async {
    writes++;
    if (!overlap) throw const ApiException(409, 'Conflict');
  }

  @override
  Future<ScheduleIndex> schedules() async {
    return ScheduleIndex.fromJson({
      'settings': {'enabled': true, 'access': 'read'},
      'tasks': [
        {
          'id': 'task',
          'revision': 1,
          'state': 'paused',
          'next_at': 0,
          'unread': 0,
          'definition': {
            'name': 'Test',
            'trigger': {'frequency': 'daily', 'time': '10:00', 'timezone': 'UTC'},
            'action': {'type': 'reminder', 'message': 'Test reminder'},
          },
        },
      ],
    });
  }

  @override
  Future<List<ScheduleRun>> scheduleHistory(String id, int offset) async {
    offsets.add(offset);
    if (overlap) {
      return List.generate(offset == 60 ? 2 : 30, (i) {
        final row = offset + i - (offset > 0 || writes > 0 ? 1 : 0);
        return ScheduleRun.fromJson({
          'id': 'run-$row',
          'state': 'completed',
          'result': 'Result $row',
          'scheduled_at': 100000,
          'manual': true,
        });
      });
    }
    if (offsets.length == 2) throw const ApiException(503, 'History failed');
    return List.generate(
      offset == 0 ? 30 : 1,
      (i) => ScheduleRun.fromJson({
        'id': 'run-${offset + i}',
        'state': 'completed',
        'result': '',
        'scheduled_at': 100000 - (offset + i) * 60,
        'manual': false,
      }),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Future<void> _open(WidgetTester t, Widget page) async {
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(body: page),
    ),
  );
}

void main() {
  testWidgets('history keeps expansion by id across overlap and prepended refresh', (t) async {
    await t.binding.setSurfaceSize(const Size(900, 7200));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = _Session();
    addTearDown(session.dispose);
    session.api.overlap = true;
    await _open(t, SchedulesPage(session: session, id: 'task'));
    await t.pumpAndSettle();
    final row = find.byKey(const ValueKey('run-0'));
    await t.tap(row);
    await t.pumpAndSettle();
    expect(t.widget<TRDisclosureRow>(row).open, isTrue);
    for (final count in [59, 61]) {
      await t.tap(find.text(currentMessages.commonLoadMore));
      await t.pumpAndSettle();
      expect(find.byType(TRDisclosureRow), findsNWidgets(count));
    }
    expect(session.api.offsets, [0, 30, 60]);
    await t.tap(find.text(currentMessages.schedulesRun));
    await t.pumpAndSettle();
    expect(session.api.offsets, [0, 30, 60, 0, 30, 60]);
    expect(t.widget<TRDisclosureRow>(row).open, isTrue);
    expect(t.widget<TRDisclosureRow>(find.byKey(const ValueKey('run--1'))).open, isFalse);
    expect(find.byType(TRDisclosureRow), findsNWidgets(62));
  });
  testWidgets('history retry appends the failed offset exactly once', (t) async {
    await t.binding.setSurfaceSize(const Size(900, 4800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = _Session();
    addTearDown(session.dispose);
    await _open(t, SchedulesPage(session: session, id: 'task'));
    await t.pumpAndSettle();
    final more = find.text(currentMessages.commonLoadMore);
    await t.tap(more);
    await t.pumpAndSettle();
    expect(find.text('History failed'), findsOneWidget);
    final retry = find.text(currentMessages.routerRetry);
    final stale = t.widget<TRButton>(find.ancestor(of: retry, matching: find.byType(TRButton))).onPressed!;
    await t.tap(retry);
    stale();
    await t.pumpAndSettle();
    stale();
    await t.pumpAndSettle();
    expect(session.api.offsets, [0, 30, 30]);
    expect(find.byType(TRDisclosureRow), findsNWidgets(31));
    expect(more, findsNothing);
    expect(retry, findsNothing);
    await t.tap(find.text(currentMessages.schedulesRun));
    await t.pumpAndSettle();
    expect(find.text('Conflict'), findsOneWidget);
    expect(retry, findsNothing);
    expect(session.api.writes, 1);
  });

  testWidgets('changing selection retires the failed history retry', (t) async {
    await t.binding.setSurfaceSize(const Size(900, 4800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = _Session();
    addTearDown(session.dispose);
    await _open(t, SchedulesPage(session: session, id: 'task'));
    await t.pumpAndSettle();
    await t.tap(find.text(currentMessages.commonLoadMore));
    await t.pumpAndSettle();
    final retry = find.text(currentMessages.routerRetry);
    final stale = t.widget<TRButton>(find.ancestor(of: retry, matching: find.byType(TRButton))).onPressed!;
    await _open(t, SchedulesPage(session: session, viewer: true));
    await t.pumpAndSettle();
    stale();
    await t.pumpAndSettle();
    expect(session.api.offsets, [0, 30]);
    expect(retry, findsNothing);
    expect(find.byType(TRDisclosureRow), findsNothing);
  });
}
