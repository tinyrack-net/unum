import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/archive_page.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/pages/notes_page.dart';
import 'package:unum_app/src/pages/instructions_page.dart';
import 'package:unum_app/src/pages/schedules_page.dart';
import 'package:unum_app/src/pages/skills_page.dart';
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
  int version = 1;
  int? savedRevision;

  @override
  Future<void> changeSchedule(ScheduledTask task, String operation, [ScheduleJson? definition]) async {
    savedRevision = task.revision;
    throw const ApiException(409, 'Conflict');
  }

  Completer<void>? pending;
  String get title => 'Snapshot $version';

  @override
  Future<AgentProfiles> agents() async {
    await pending?.future;
    return AgentProfiles(
      revision: version,
      defaultId: 'a',
      agents: [AgentProfile(id: 'a', name: title)],
    );
  }

  @override
  Future<List<Project>> projects() async => [];
  @override
  Future<Note> readNote(String id, String? project) async {
    await pending?.future;
    return Note.fromJson({
      'id': id,
      'project_id': project,
      'title': title,
      'content': 'Body',
      'revision': version,
    });
  }

  @override
  Future<(List<Note>, bool)> searchNotes(String? project, String query, int offset) async =>
      ([await readNote('note', project)], false);
  @override
  Future<TranscriptPage> archivedItems(String id, {int? before}) async {
    await pending?.future;
    return TranscriptPage([UserItem(title)]);
  }

  @override
  Future<Map<String, dynamic>> capsuleInfo(String name) async {
    await pending?.future;
    return {
      'name': name,
      'manifest': {
        'tools': {title: <String, dynamic>{}},
      },
      'stored_keys': 1,
    };
  }

  @override
  Future<SkillDetail> skill(String id) async {
    await pending?.future;
    return SkillDetail.fromJson({
      'id': id,
      'source': 'system',
      'name': title,
      'description': 'Demo',
      'body': 'Instructions',
      'revision': '$version',
      'enabled': true,
      'updated_at': 1,
      'files': [],
    });
  }

  @override
  Future<CapsulePage> capsulePage({String q = '', String? cursor, String? id}) async {
    await pending?.future;
    return CapsulePage([PodSummary('demo', title, version)]);
  }

  @override
  Future<List<String>> capsules() async => [];
  @override
  Future<ScheduleIndex> schedules({String? id, String? q, String? state, String? cursor}) async {
    await pending?.future;
    return ScheduleIndex.fromJson({
      'settings': {'enabled': true, 'access': 'read'},
      'tasks': [
        {
          'id': 'task',
          'revision': version,
          'state': 'paused',
          'next_at': 0,
          'unread': 0,
          'definition': {
            'name': title,
            'trigger': {'frequency': 'daily', 'time': '10:00', 'timezone': 'UTC'},
            'action': {'type': 'reminder', 'message': 'Test reminder'},
          },
        },
      ],
    });
  }

  @override
  Future<List<ScheduleRun>> scheduleHistory(String id, {int? before, int limit = 30}) async => [];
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
  final pages = <String, (String, Widget Function(_Session))>{
    'archive transcript': ('conversations', (s) => ArchiveViewer(session: s, id: 'chat', title: 'Archive')),
    'agents': ('instructions', (s) => InstructionsPage(session: s)),
    'instructions': ('instructions', (s) => InstructionsPage(session: s, id: 'a')),
    'note editor': ('notes', (s) => NotesPage(session: s, id: 'note')),
    'note list': ('notes', (s) => NotesPage(session: s, viewer: true)),
    'capsule library': ('capsules', (s) => CapsulesSettings(session: s)),
    'capsule': ('capsules', (s) => CapsulesSettings(session: s, name: 'demo')),
    'skill': ('skills', (s) => SkillEditor(session: s, id: 'demo')),
    'schedule': ('schedules', (s) => SchedulesPage(session: s, id: 'task')),
    'schedule editor': (
      'schedules',
      (s) => SchedulesPage(session: s, id: 'task', editor: ScheduleEditor.edit),
    ),
  };
  for (final entry in pages.entries) {
    testWidgets('${entry.key}: live data is visible on reentry before revalidation', (t) async {
      final session = _Session();
      addTearDown(session.dispose);
      final (resource, page) = entry.value;
      await t.binding.setSurfaceSize(const Size(1280, 1500));
      addTearDown(() => t.binding.setSurfaceSize(null));
      void heartbeat(int version) => session.activity.accept({
        'type': version == 1 ? 'snapshot' : 'heartbeat',
        'activities': <dynamic>[],
        'resources': {
          'instance_id': 'demo',
          'projects': 1,
          'conversations': resource == 'conversations' ? version : 1,
          'collections': {if (resource != 'conversations') resource: version},
        },
      });
      heartbeat(1);
      await _open(t, page(session));
      await t.pumpAndSettle();
      expect(find.text('Snapshot 1'), findsWidgets);
      session.api.version = 2;
      heartbeat(2);
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      expect(find.text('Snapshot 2'), findsWidgets);
      await t.pumpWidget(const SizedBox.shrink());
      heartbeat(3);
      session.api.version = 3;
      final gate = session.api.pending = Completer<void>();
      await _open(t, page(session));
      await t.pump();
      expect(find.text('Snapshot 2'), findsWidgets);
      if (entry.key == 'schedule') expect(find.text('No runs yet.'), findsOneWidget);
      gate.complete();
      await t.pumpAndSettle();
      expect(find.text('Snapshot 3'), findsWidgets);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('a note with the same id in another scope cannot seed the editor', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await _open(t, NotesPage(session: session, id: 'note'));
    await t.pumpAndSettle();
    await t.pumpWidget(const SizedBox.shrink());
    final gate = session.api.pending = Completer<void>();
    session.api.version = 2;
    await _open(t, NotesPage(session: session, id: 'note', project: 'project'));
    await t.pump();
    expect(find.text('Snapshot 1'), findsNothing);
    gate.complete();
    await t.pumpAndSettle();
    expect(find.text('Snapshot 2'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
  for (final key in ['note editor', 'instructions']) {
    testWidgets('$key: typing during revalidation preserves local edits', (t) async {
      final session = _Session();
      addTearDown(session.dispose);
      final page = pages[key]!.$2;
      await _open(t, page(session));
      await t.pumpAndSettle();
      await t.pumpWidget(const SizedBox.shrink());
      final gate = session.api.pending = Completer<void>();
      session.api.version = 2;
      await _open(t, page(session));
      await t.enterText(find.byType(EditableText).first, 'Local draft');
      gate.complete();
      await t.pumpAndSettle();
      expect(find.text('Local draft'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('a delayed schedule revalidation cannot replace a draft or its revision', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    Widget page() => SchedulesPage(session: session, id: 'task', editor: ScheduleEditor.edit);
    await _open(t, page());
    await t.pumpAndSettle();
    await t.pumpWidget(const SizedBox.shrink());
    final gate = session.api.pending = Completer<void>();
    session.api.version = 2;
    await _open(t, page());
    await t.enterText(find.byType(EditableText).first, 'Local draft');
    gate.complete();
    await t.pumpAndSettle();
    expect(find.text('Local draft'), findsOneWidget);
    expect(find.text('Snapshot 2'), findsNothing);
    await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Save task'));
    await t.pumpAndSettle();
    expect(session.api.savedRevision, 1);
    await t.pumpWidget(const SizedBox.shrink());
  });
}
