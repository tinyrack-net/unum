import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/pages/home_shell.dart';
import 'package:unum_app/src/pages/notes_page.dart';
import 'package:unum_app/src/pages/schedules_page.dart';
import 'package:unum_app/src/session.dart';

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    conversations = [];
    activity.resources.reload = null;
    emit(0);
  }

  @override
  final _Api api = _Api();

  void emit(int revision) => activity.accept({
    'type': revision == 0 ? 'snapshot' : 'resources_changed',
    'activities': [],
    'resources': {
      'instance_id': 'server',
      'conversations': 0,
      'projects': 0,
      'collections': {
        for (final key in ['notes', 'schedules', 'capsules']) key: revision,
      },
    },
  });
}

class _Api implements CoreApi {
  int scheduleReads = 0, unreadReads = 0, failures = 0;
  String title = 'Original';
  final terms = <String>[];
  Completer<(List<Note>, bool)>? pending;

  @override
  Future<List<Project>> projects() async => [];
  @override
  Future<String> noteAccess() async => 'read';
  @override
  Future<Note> readNote(String id, String? project) async =>
      Note.fromJson({'id': id, 'title': title, 'content': 'Note body', 'revision': 1});
  @override
  Future<(List<Note>, bool)> searchNotes(String? project, String query, int offset) async {
    terms.add(query);
    final wait = pending;
    pending = null;
    if (wait != null) return wait.future;
    return ([await readNote('n', project)], false);
  }

  @override
  Future<List<String>> capsules() async {
    if (failures > 0) {
      failures--;
      throw const ApiException(503, 'Unavailable');
    }
    return [title];
  }

  @override
  Future<ScheduleIndex> schedules() async {
    scheduleReads++;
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
            'name': title,
            'trigger': {'frequency': 'daily', 'time': '10:00', 'timezone': 'UTC'},
          },
        },
      ],
    });
  }

  @override
  Future<int> unreadSchedules() async => ++unreadReads;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Future<_Session> _mount(WidgetTester t, Widget Function(_Session) page) async {
  final session = _Session();
  addTearDown(session.dispose);
  await t.binding.setSurfaceSize(const Size(1280, 1200));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(body: page(session)),
    ),
  );
  await t.pumpAndSettle();
  return session;
}

Future<void> sync(WidgetTester t) async {
  await t.pump(const Duration(seconds: 2));
  await t.pumpAndSettle();
}

void main() {
  testWidgets('note refresh uses applied search and cannot replace a later submission', (t) async {
    final session = await _mount(t, (s) => NotesPage(session: s));
    await t.enterText(find.byType(EditableText), 'draft query');
    final wait = session.api.pending = Completer<(List<Note>, bool)>();
    session.emit(1);
    await sync(t);
    expect(session.api.pending, isNull);
    expect(session.api.terms.last, '');
    expect(find.text('draft query'), findsOneWidget);
    session.api.title = 'New result';
    await t.testTextInput.receiveAction(TextInputAction.done);
    await t.pumpAndSettle();
    wait.complete((<Note>[], false));
    await t.pump();
    await t.pump();
    expect(find.text('New result'), findsOneWidget);
    expect(session.api.terms.last, 'draft query');
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('note draft stays on its original revision', (t) async {
    final session = await _mount(t, (s) => NotesPage(session: s, id: 'n'));
    await t.enterText(find.byType(EditableText).first, 'Local draft');
    session.api.title = 'Remote';
    session.emit(1);
    await sync(t);
    expect(find.text('Local draft'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('capsules have error retry and recover a failed live read without another event', (t) async {
    final session = await _mount(t, (s) {
      s.api.failures = 1;
      return CapsulesSettings(session: s);
    });
    expect(find.byIcon(LucideIcons.refreshCw), findsNothing);
    await t.tap(find.text('Retry'));
    await t.pumpAndSettle();
    expect(find.text('Original'), findsOneWidget);
    session.api
      ..failures = 1
      ..title = 'Remote';
    session.emit(1);
    await sync(t);
    await sync(t);
    expect(find.text('Remote'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
  });

  for (final home in [false, true]) {
    testWidgets('${home ? 'Unread badge' : 'Schedule list'} updates on events without polling', (t) async {
      final session = await _mount(
        t,
        (s) => home
            ? HomeShell(session: s, location: '/', child: const SizedBox.expand())
            : SchedulesPage(session: s),
      );
      int reads() => home ? session.api.unreadReads : session.api.scheduleReads;
      final before = reads();
      expect(before, greaterThan(0));
      expect(find.byIcon(LucideIcons.refreshCw), findsNothing);
      await t.pump(const Duration(seconds: 20));
      expect(reads(), before);
      session.api.title = 'Updated task';
      session.emit(1);
      await sync(t);
      expect(reads(), greaterThan(before));
      expect(find.text(home ? 'Task updates (${reads()})' : 'Updated task'), findsOneWidget);
    });
  }
}
