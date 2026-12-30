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
import 'package:unum_app/src/pages/skills_page.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart' show SettingsEmptyState, SettingsPage;
import 'package:unum_app/src/widgets.dart' show AppDensity;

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
  final offsets = <int>[];
  final terms = <String>[];
  Completer<(List<Note>, bool)>? pending;

  final folders = <Project>[];
  @override
  Future<List<Project>> projects() async => folders;
  @override
  Future<String> noteAccess() async => 'read';
  @override
  Future<Note> readNote(String id, String? project) async =>
      Note.fromJson({'id': id, 'project_id': project, 'title': title, 'content': 'Note body', 'revision': 1});

  final deletedNotes = <Note>[];
  final deletedSkills = <String>[];
  @override
  Future<void> deleteNote(Note note) async {
    deletedNotes.add(note);
    throw const ApiException(503, 'Delete failed');
  }

  @override
  Future<SkillDetail> skill(String id) async => SkillDetail.fromJson({
    'id': id,
    'name': 'saved-name',
    'description': 'Example',
    'source': id == 'builtin' ? 'system' : 'user',
    'enabled': skillEnabled,
    'updated_at': 0,
    'files': [],
    'body': 'Body',
    'revision': 'one',
  });

  bool skillEnabled = true;
  final skillSaves = <(String?, bool)>[];
  final skillToggles = <(String, bool)>[];

  @override
  Future<void> setSkillEnabled(String id, bool enabled) async {
    skillToggles.add((id, enabled));
  }

  @override
  Future<SkillDetail> saveSkill({
    String? revision,
    String? metadata,
    String? id,
    required String name,
    required String description,
    required String body,
    required bool enabled,
    required List<SkillFileData> files,
    List<String>? directories,
  }) async {
    skillSaves.add((id, enabled));
    skillEnabled = enabled;
    return skill(id!);
  }

  @override
  Future<void> deleteSkill(String id) async {
    deletedSkills.add(id);
    throw const ApiException(503, 'Delete failed');
  }

  @override
  Future<(List<Note>, bool)> searchNotes(String? project, String query, int offset) async {
    offsets.add(offset);
    terms.add(query);
    final wait = pending;
    pending = null;
    if (wait != null) return wait.future;
    return ([await readNote('n', project)], false);
  }

  @override
  Future<Map<String, dynamic>> capsuleInfo(String name) async => {
    'name': name,
    'stored_keys': 0,
    'manifest': {
      'tools': {
        'Archive': {'description': 'Save a copy'},
        'Read': {'description': 'Read'},
      },
    },
  };

  final capsuleReads = <(String, String?, String?)>[];
  Completer<CapsulePage>? pendingCapsules;

  @override
  Future<CapsulePage> capsulePage({String q = '', String? cursor, String? id}) async {
    capsuleReads.add((q, cursor, id));
    final pending = pendingCapsules;
    pendingCapsules = null;
    if (pending != null) return pending.future;
    if (q == 'paged') {
      if (cursor != null) return CapsulePage([PodSummary('tail', '$title tail', 1)]);
      return CapsulePage([for (var i = 0; i < 48; i++) PodSummary('$i', '$title $i', 1)], 'second');
    }
    if (q == 'missing') return const CapsulePage([]);
    if (q == 'server') return const CapsulePage([PodSummary('x', 'Ranked result', 1)]);
    if (failures > 0) {
      failures--;
      throw const ApiException(503, 'Unavailable');
    }
    return CapsulePage([PodSummary(title, title, 1)]);
  }

  final scheduleFilters = <(String?, String?)>[];

  @override
  Future<ScheduleIndex> schedules({String? id, String? q, String? state, String? cursor}) async {
    scheduleReads++;
    scheduleFilters.add((q, state));
    return ScheduleIndex.fromJson({
      'settings': {'enabled': true, 'access': 'read'},
      'tasks': [
        if ((state == null || state == 'paused') && title.toLowerCase().contains(q ?? ''))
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
  for (final schedule in [true, false]) {
    testWidgets('access picker keeps explanations in the sheet: schedule=$schedule', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 844);
      addTearDown(t.view.reset);
      await _mount(
        t,
        (s) => AppDensity(
          child: schedule ? SchedulesPage(session: s) : NotesPage(session: s),
        ),
      );
      final field = find.byType(TRSelect<String>);
      final l = t.element(field).l10n;
      final select = t.widget<TRSelect<String>>(field);
      expect(select.value, 'read');
      expect(select.inlineValue, isTrue);
      expect(select.helperText, isNull);
      expect(select.items.map((i) => i.value), ['off', 'read', 'read_write']);
      final details = schedule
          ? [l.scheduleOffChoice, l.scheduleReadChoice, l.scheduleWriteChoice]
          : [l.notesAccessHint, l.notesReadChoice, l.notesWriteChoice];
      expect(select.items.map((i) => i.description), details);
      for (final d in details) {
        expect(find.text(d), findsNothing);
      }
      await t.tap(field);
      await t.pumpAndSettle();
      expect(find.byType(TRDrawer), findsOneWidget);
      for (final d in details) {
        expect(find.text(d), findsOneWidget);
      }
      await t.tap(find.text(details[1]));
      await t.pumpAndSettle();
      expect(find.byType(TRDrawer), findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('preview cards reflow and search keeps a single aligned toolbar', (t) async {
    await _mount(t, (s) {
      s.api.folders.add(Project.fromJson({'id': 'p', 'name': 'Work', 'env': 'desktop', 'path': '/work'}));
      s.api.pending = Completer<(List<Note>, bool)>()
        ..complete((
          [
            for (var i = 0; i < 4; i++)
              Note.fromJson({
                'id': '$i',
                'title': 'Title $i',
                'content': '## Preview $i\n- Check',
                'revision': 1,
              }),
          ],
          false,
        ));
      return AppDensity(child: NotesPage(session: s, viewer: true));
    });
    Rect title(int i) => t.getRect(find.text('Title $i'));
    expect(title(3).top, title(0).top);
    expect(find.text('Preview 0\n• Check'), findsOneWidget);
    await t.binding.setSurfaceSize(const Size(390, 844));
    await t.pumpAndSettle();
    expect(title(1).top, title(0).top);
    expect(title(2).left, title(0).left);
    expect(title(2).top, greaterThan(title(0).bottom));
    final add = find.byIcon(LucideIcons.plus);
    expect(
      t.widget<TRIconButton>(find.ancestor(of: add, matching: find.byType(TRIconButton))).appearance,
      TRAppearance.ghost,
    );
    final right = t.getCenter(add);
    final initialFilter = t.getCenter(find.byIcon(LucideIcons.listFilter));
    final search = t.getCenter(find.byIcon(LucideIcons.search));
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    final filter = t.getCenter(find.byIcon(LucideIcons.listFilter));
    expect(filter, initialFilter);
    expect(t.getCenter(add), right);
    expect(t.getCenter(find.byIcon(LucideIcons.search)), search);
    expect(t.getCenter(find.byType(TRTextField)).dy, filter.dy);
    expect(t.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('task search intersects status and closing keeps status', (t) async {
    final session = await _mount(t, (s) => SchedulesPage(session: s, viewer: true));
    await t.binding.setSurfaceSize(const Size(390, 844));
    await t.pumpAndSettle();
    expect(t.getCenter(find.byIcon(LucideIcons.plus)).dy, t.getCenter(find.text('Scheduled tasks')).dy);
    expect(t.getCenter(find.byIcon(LucideIcons.plus)).dx, greaterThan(300));
    expect(find.byType(EditableText), findsNothing);
    await t.tap(find.byIcon(LucideIcons.listFilter));
    await t.pumpAndSettle();
    await t.tap(find.text('Paused').first);
    await t.pumpAndSettle();
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'missing');
    await t.pump(const Duration(milliseconds: 250));
    await t.pumpAndSettle();
    expect(find.text('Original'), findsNothing);
    expect(session.api.scheduleFilters.last, ('missing', 'paused'));
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    expect(find.text('Original'), findsOneWidget);
    expect(session.api.scheduleFilters.last, (null, 'paused'));
    expect(find.text('Paused'), findsWidgets);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('notes settings only loads access without a list link', (t) async {
    final session = await _mount(t, (s) => NotesPage(session: s));
    final l = t.element(find.byType(NotesPage)).l10n;
    expect(find.text(l.notesAccess), findsOneWidget);
    expect(find.text(l.manageNotes), findsNothing);
    expect(find.byType(EditableText), findsNothing);
    expect(session.api.terms, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('empty notes hide the create action immediately while search debounces', (t) async {
    final session = await _mount(t, (s) {
      s.api.pending = Completer<(List<Note>, bool)>()..complete((<Note>[], false));
      return NotesPage(session: s, viewer: true, autofocus: true);
    });
    final l = t.element(find.byType(NotesPage)).l10n;
    expect(find.text(l.notesNone), findsOneWidget);
    expect(find.text(l.notesNew), findsOneWidget);
    session.api.pending = Completer<(List<Note>, bool)>()..complete((<Note>[], false));
    await t.enterText(find.byType(EditableText), 'draft');
    await t.pump();
    expect(find.text(l.notesNone), findsNothing);
    expect(find.text(l.notesNew), findsNothing);
    expect(find.text(l.notesEmpty), findsNothing);
    expect(session.api.terms, ['']);
    await t.pump(const Duration(milliseconds: 300));
    await t.pumpAndSettle();
    expect(session.api.terms, ['', 'draft']);
    expect(find.text(l.notesEmpty), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('viewer waits 300ms from IME commit even when the text is unchanged', (t) async {
    final session = await _mount(t, (s) => NotesPage(session: s, viewer: true, autofocus: true));
    final input = find.byType(EditableText);
    expect(t.widget<EditableText>(input).focusNode.hasFocus, isTrue);
    expect(find.text('Notes access'), findsNothing);
    const composing = TextEditingValue(
      text: '메모',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    );
    t.testTextInput.updateEditingValue(composing);
    await t.pump(const Duration(milliseconds: 500));
    expect(session.api.terms, ['']);
    t.testTextInput.updateEditingValue(composing.copyWith(composing: TextRange.empty));
    await t.pump(const Duration(milliseconds: 299));
    expect(session.api.terms, ['']);
    await t.pump(const Duration(milliseconds: 1));
    expect(session.api.terms, ['', '메모']);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('retry after load more requests the failed note offset and keeps the first page', (t) async {
    final session = await _mount(t, (s) {
      final first = Note.fromJson({'id': 'first', 'title': 'First page', 'content': 'Body', 'revision': 1});
      s.api.pending = Completer<(List<Note>, bool)>()..complete(([first], true));
      return NotesPage(session: s, viewer: true);
    });
    final l = t.element(find.byType(NotesPage)).l10n;
    final next = session.api.pending = Completer<(List<Note>, bool)>();
    await t.tap(find.text(l.commonLoadMore));
    await t.pump();
    expect(session.api.offsets, [0, 1]);
    next.completeError(const ApiException(503, 'Unavailable'));
    await t.pumpAndSettle();
    expect(find.text('First page'), findsOneWidget);
    session.api.title = 'Second page';
    await t.tap(find.text(l.routerRetry));
    await t.pumpAndSettle();
    expect(session.api.offsets, [0, 1, 1]);
    expect(find.text('First page'), findsOneWidget);
    expect(find.text('Second page'), findsOneWidget);
    expect(find.text(l.routerRetry), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('note refresh and live search serialize reads and drop stale results and errors', (t) async {
    final session = await _mount(t, (s) => NotesPage(session: s, viewer: true));
    expect(find.byType(EditableText), findsNothing);
    await t.tap(find.byIcon(LucideIcons.search));
    await t.pumpAndSettle();
    final wait = session.api.pending = Completer<(List<Note>, bool)>();
    session.emit(1);
    await sync(t);
    expect(session.api.pending, isNull);
    final input = find.byType(EditableText);
    await t.enterText(input, 'draft');
    await t.pump(const Duration(milliseconds: 300));
    expect(session.api.terms, ['', '']);
    final next = session.api.pending = Completer<(List<Note>, bool)>();
    wait.complete((<Note>[], false));
    await t.pump();
    await t.pump();
    expect(find.text('Original'), findsOneWidget);
    expect(session.api.terms.last, 'draft');
    await t.enterText(input, 'new');
    await t.pump(const Duration(milliseconds: 200));
    await t.enterText(input, '  newest  ');
    await t.pump(const Duration(milliseconds: 300));
    expect(session.api.terms.last, 'draft');
    session.api.title = 'New result';
    next.completeError(const ApiException(503, 'Stale'));
    await t.pumpAndSettle();
    expect(find.text('Stale'), findsNothing);
    expect(find.text('New result'), findsOneWidget);
    expect(session.api.terms, ['', '', 'draft', 'newest']);
    await t.pumpWidget(const SizedBox.shrink());
  });

  Finder skillSave() => find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Save');
  Finder skillRow(String label) => find.widgetWithText(TRNavigationRow, label);

  testWidgets('skill toggle stays local until the header save button is pressed', (t) async {
    final session = await _mount(t, (s) => SkillEditor(session: s, id: 'original-id'));
    final save = skillSave();
    expect(find.text(t.element(find.byType(SkillEditor)).l10n.skillsSelectionHint), findsNothing);
    expect(find.descendant(of: save, matching: find.byIcon(LucideIcons.save)), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Show more'), findsNothing);
    expect(t.widget<TRNavigationRow>(skillRow('Download saved ZIP')).onPressed, isNotNull);
    final toggle = skillRow('Use this skill');
    expect(t.widget<TRNavigationRow>(toggle).checked, isTrue);
    await t.tap(toggle);
    await t.pumpAndSettle();
    expect(t.widget<TRNavigationRow>(toggle).checked, isFalse);
    expect(session.api.skillSaves, isEmpty);
    expect(session.api.skillToggles, isEmpty);
    await t.tap(save);
    await t.pumpAndSettle();
    expect(session.api.skillSaves, [('original-id', false)]);
    expect(session.api.skillToggles, isEmpty);
    expect(t.widget<TRNavigationRow>(toggle).checked, isFalse);
  });

  testWidgets('built-in skill shows disabled editor controls but allows ZIP download', (t) async {
    await _mount(t, (s) => SkillEditor(session: s, id: 'builtin'));
    final l = t.element(find.byType(SkillEditor)).l10n;
    expect(find.text(l.skillsSystemSkillReadOnly), findsOneWidget);
    final fields = t.widgetList<TRTextField>(find.byType(TRTextField));
    expect(fields.map((field) => field.controller!.text), ['saved-name', 'Example', 'Body']);
    expect(fields.map((field) => field.enabled), everyElement(isFalse));
    expect(t.widget<TRIconButton>(skillSave()).onPressed, isNull);
    expect(t.widget<TRNavigationRow>(skillRow('Use this skill')).enabled, isFalse);
    for (final label in ['Add reference file', 'Delete skill']) {
      expect(t.widget<TRNavigationRow>(skillRow(label)).onPressed, isNull);
    }
    expect(t.widget<TRNavigationRow>(skillRow('Download saved ZIP')).onPressed, isNotNull);
  });

  testWidgets('skill deletion requires a clean draft and confirms the stored name', (t) async {
    final session = await _mount(t, (s) => SkillEditor(session: s, id: 'original-id'));
    for (final draft in ['changed', '', 'another']) {
      await t.enterText(find.byType(EditableText).first, draft);
      await t.pumpAndSettle();
      final delete = skillRow('Delete skill');
      await t.ensureVisible(delete);
      await t.pumpAndSettle();
      expect(t.widget<TRNavigationRow>(delete).onPressed, isNull);
    }
    await t.enterText(find.byType(EditableText).first, 'saved-name');
    await t.pumpAndSettle();
    for (final action in ['Cancel', 'Delete']) {
      final delete = skillRow('Delete skill');
      await t.ensureVisible(delete);
      await t.pumpAndSettle();
      await t.tap(delete);
      await t.pumpAndSettle();
      expect(find.text('Delete saved-name?'), findsOneWidget);
      expect(session.api.deletedSkills, isEmpty);
      await t.tap(find.text(action));
      await t.pumpAndSettle();
      expect(t.widget<EditableText>(find.byType(EditableText).first).controller.text, 'saved-name');
    }
    expect(session.api.deletedSkills, ['original-id']);
    expect(find.text('Delete failed'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  for (final scope in <String?>[null, 'p', 'q']) {
    testWidgets('note deletion uses stored title and scope $scope, only after restoring draft', (t) async {
      final session = await _mount(t, (s) {
        for (final id in ['p', 'q']) {
          s.api.folders.add(Project.fromJson({'id': id, 'name': 'Folder $id', 'env': 'box', 'path': '/$id'}));
        }
        return NotesPage(session: s, id: 'n', project: scope);
      });
      await t.enterText(find.byType(EditableText).first, 'Draft');
      await t.pumpAndSettle();
      final delete = find.widgetWithText(TRNavigationRow, 'Delete');
      expect(t.widget<TRNavigationRow>(delete).onPressed, isNull);
      await t.enterText(find.byType(EditableText).first, 'Original');
      await t.pumpAndSettle();
      for (final action in ['Cancel', 'Delete']) {
        await t.ensureVisible(delete);
        await t.pumpAndSettle();
        await t.tap(delete);
        await t.pumpAndSettle();
        final description = t.widget<TRAlertDialog>(find.byType(TRAlertDialog)).description! as Text;
        expect(description.data, contains('Original\nScope: ${scope == null ? 'Global' : 'Folder $scope'}'));
        expect(description.data, isNot(contains('Draft')));
        expect(description.data, isNot(contains('Discard changes?')));
        expect(session.api.deletedNotes, isEmpty);
        await t.tap(find.text(action).last);
        await t.pumpAndSettle();
        expect(find.text('Original'), findsOneWidget);
      }
      final note = session.api.deletedNotes.single;
      expect((note.id, note.project, note.revision), ('n', scope, 1));
      expect(find.text('Delete failed'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('new note lets the author change its initial project', (t) async {
    await _mount(t, (s) {
      s.api.folders.add(Project.fromJson({'id': 'p', 'name': 'Work', 'env': 'desktop', 'path': '/work'}));
      return NotesPage(session: s, id: 'new', project: 'p');
    });
    expect(find.text('Work'), findsOneWidget);
    t.widget<TRSelect<String>>(find.byType(TRSelect<String>)).onValueChange!('');
    await t.pumpAndSettle();
    expect(find.text('Global'), findsOneWidget);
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

  testWidgets('capsule descriptions share the trigger and do not repeat the tool name', (t) async {
    await _mount(t, (s) => CapsulesSettings(session: s, name: s.api.title));
    final rows = find.byType(TRDisclosureRow);
    expect(rows, findsNWidgets(2));
    expect(find.text('Read'), findsOneWidget);
    expect(find.byIcon(LucideIcons.squareFunction), findsNWidgets(2));
    final first = t.getRect(rows.first);
    final second = t.getRect(rows.last);
    final title = t.getRect(find.text('Archive'));
    final description = t.getRect(find.text('Save a copy'));
    expect(title.left, description.left);
    expect(title.left, t.getRect(find.text('Read')).left);
    expect(first.height, greaterThan(second.height));
    expect(title.top - first.top, closeTo(first.bottom - description.bottom, .01));
    expect(t.getCenter(find.text('Read')).dy, closeTo(second.center.dy, .01));
    await t.tap(find.text('Save a copy'));
    await t.pumpAndSettle();
    expect(t.getRect(rows.first).height, greaterThan(first.height));
    expect(t.getRect(find.text('Archive')), title);
    await t.tap(find.text('Archive'));
    await t.pumpAndSettle();
    expect(t.getRect(rows.first), first);
    expect(t.getRect(rows.last), second);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('capsule pagination coalesces repeat requests and revalidates the loaded search', (t) async {
    final session = await _mount(t, (s) => CapsulesSettings(session: s));
    final api = session.api;
    SettingsPage page() => t.widget<SettingsPage>(find.byType(SettingsPage));
    final tools = page().tools!;
    tools.controller.text = 'paged';
    tools.changed('paged');
    await t.pump(const Duration(milliseconds: 300));
    await t.pumpAndSettle();
    final next = page().next!;
    next();
    next();
    await t.pumpAndSettle();
    expect(page().next, isNull);
    expect(api.capsuleReads, [('', null, null), ('paged', null, null), ('paged', 'second', null)]);
    api.title = 'Updated';
    session.emit(1);
    await sync(t);
    expect(find.text('Updated 0'), findsOneWidget);
    expect(api.capsuleReads.skip(3), [('paged', null, null), ('paged', 'second', null)]);
  });

  testWidgets('capsule search debounces, ignores a late read and clears via a fresh page', (t) async {
    final session = await _mount(t, (s) => CapsulesSettings(session: s));
    final api = session.api;
    SettingsPage page() => t.widget<SettingsPage>(find.byType(SettingsPage));
    void search(String term) {
      final tools = page().tools!;
      tools.controller.text = term;
      tools.changed(term);
    }

    final delayed = api.pendingCapsules = Completer<CapsulePage>();
    search('skip');
    search('old');
    await t.pump(const Duration(milliseconds: 300));
    search(' server ');
    await t.pump(const Duration(milliseconds: 300));
    delayed.complete(const CapsulePage([PodSummary('late', 'Stale result', 1)]));
    await t.pumpAndSettle();
    expect(find.text('Ranked result'), findsOneWidget);
    expect(find.text('Stale result'), findsNothing);
    search('missing');
    await t.pump(const Duration(milliseconds: 300));
    await t.pumpAndSettle();
    t.widget<SettingsEmptyState>(find.byType(SettingsEmptyState)).onPressed!();
    await t.pumpAndSettle();
    expect(page().tools!.controller.text, isEmpty);
    expect(find.text('Original'), findsOneWidget);
    expect(api.capsuleReads.map((read) => read.$1), ['', 'old', 'server', 'missing', '']);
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
            : SchedulesPage(session: s, viewer: true),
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
      expect(find.text(home ? '${reads()}' : 'Updated task'), findsOneWidget);
    });
  }
}
