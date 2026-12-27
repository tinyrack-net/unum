import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/asset_documents.dart';
import 'package:unum_app/src/pages/notes_page.dart';
import 'package:unum_app/src/pages/skills_page.dart';
import 'package:unum_app/src/session.dart';

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    conversations = [];
  }
  @override
  final _Api api = _Api();
}

class _Api implements CoreApi {
  Completer<void>? pending;
  final noteSaves = <(String, String)>[];
  final skillSaves = <String>[];

  @override
  Future<List<Project>> projects() async => [];
  @override
  Future<Note> readNote(String id, String? project) async => Note.fromJson({
    'id': id,
    'project_id': project,
    'title': 'Original',
    'content': 'Note body',
    'revision': 1,
  });
  @override
  Future<void> saveNote(String? project, Note? n, String title, String content) async {
    noteSaves.add((title, content));
    await pending?.future;
  }

  SkillDetail _skill(String id, String name, String description, String body) => SkillDetail.fromJson({
    'id': id,
    'name': name,
    'description': description,
    'source': 'user',
    'enabled': true,
    'updated_at': 0,
    'files': [
      {'path': 'guide.md', 'content': 'Guide'},
    ],
    'body': body,
    'revision': 'r${skillSaves.length}',
  });
  @override
  Future<SkillDetail> skill(String id) async => _skill(id, 'saved-name', 'Example', 'Body');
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
    skillSaves.add(body);
    await pending?.future;
    return _skill(id ?? 'created', name, description, body);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

Widget _app(Widget home) =>
    MaterialApp(localizationsDelegates: appDelegates, theme: TinyrackTheme.light(), home: home);

Future<_Session> _mount(WidgetTester t, Widget Function(_Session) page) async {
  final session = _Session();
  addTearDown(session.dispose);
  await t.binding.setSurfaceSize(const Size(1280, 1200));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(_app(Scaffold(body: page(session))));
  await t.pumpAndSettle();
  return session;
}

Finder _saveButton() => find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Save');
bool _canSave(WidgetTester t) => t.widget<TRIconButton>(_saveButton()).onPressed != null;

Future<void> _type(WidgetTester t, Finder field, String text) async {
  await t.enterText(field, text);
  await t.pump();
}

Future<void> _shortcut(WidgetTester t) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await t.sendKeyEvent(LogicalKeyboardKey.keyS);
  await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await t.pump();
}

Future<void> _openAsset(
  WidgetTester t,
  AssetDocuments draft,
  Future<void> Function() save, {
  VoidCallback? onClosed,
}) async {
  await t.binding.setSurfaceSize(const Size(1280, 900));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(_app(const Text('Home')));
  unawaited(
    openAssetEditor(
      t.element(find.text('Home')),
      draft,
      'Editor',
      save,
      confirmExit: true,
    ).then((_) => onClosed?.call()),
  );
  await t.pumpAndSettle();
}

void main() {
  testWidgets('note Save follows real changes, restoration and required fields', (t) async {
    final session = await _mount(t, (s) => NotesPage(session: s, id: 'n'));
    final title = find.byType(EditableText).first;
    expect(_canSave(t), isFalse);
    await _type(t, title, 'Changed');
    expect(_canSave(t), isTrue);
    await _type(t, title, 'Original');
    expect(_canSave(t), isFalse);
    await _type(t, title, ' Original ');
    expect(_canSave(t), isFalse);
    await _type(t, title, '   ');
    expect(_canSave(t), isFalse);
    await _shortcut(t);
    expect(session.api.noteSaves, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('new note needs both a name and content', (t) async {
    await _mount(t, (s) => NotesPage(session: s, id: 'new'));
    final fields = find.byType(EditableText);
    expect(_canSave(t), isFalse);
    await _type(t, fields.first, 'Name');
    expect(_canSave(t), isFalse);
    await _type(t, fields.last, 'Content');
    expect(_canSave(t), isTrue);
    await _type(t, fields.last, ' \n');
    expect(_canSave(t), isFalse);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a failed note save locks input meanwhile and keeps the draft', (t) async {
    final session = await _mount(t, (s) => NotesPage(session: s, id: 'n'));
    await _type(t, find.byType(EditableText).first, 'Changed');
    final pending = session.api.pending = Completer<void>();
    await t.tap(_saveButton());
    await t.pump();
    expect(t.widget<TRTextField>(find.byType(TRTextField).first).enabled, isFalse);
    pending.completeError(const ApiException(503, 'Save failed'));
    await t.pumpAndSettle();
    expect(session.api.noteSaves, [('Changed', 'Note body')]);
    expect(find.text('Save failed'), findsOneWidget);
    expect(find.text('Changed'), findsOneWidget);
    expect(_canSave(t), isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('skill Save follows real changes, restoration and validity', (t) async {
    final session = await _mount(t, (s) => SkillEditor(session: s, id: 'skill'));
    final fields = find.byType(EditableText);
    expect(_canSave(t), isFalse);
    for (final (index, original) in ['saved-name', 'Example', 'Body'].indexed) {
      await _type(t, fields.at(index), 'changed');
      expect(_canSave(t), isTrue, reason: original);
      await _type(t, fields.at(index), original);
      expect(_canSave(t), isFalse, reason: original);
    }
    await _type(t, fields.first, ' saved-name ');
    await _type(t, fields.at(1), ' Example ');
    expect(_canSave(t), isFalse);
    await _type(t, fields.first, 'Bad Name');
    expect(_canSave(t), isFalse);
    await _shortcut(t);
    expect(session.api.skillSaves, isEmpty);
    await _type(t, fields.first, 'saved-name');
    await _type(t, fields.at(1), ' ');
    expect(_canSave(t), isFalse);
    expect(find.textContaining('Describe when to use'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('new skill explains missing fields once instructions are written', (t) async {
    await _mount(t, (s) => SkillEditor(session: s, id: 'new'));
    final l = t.element(find.byType(SkillEditor)).l10n;
    expect(find.text(l.skillsWhenRequired), findsNothing);
    await _type(t, find.byType(EditableText).last, 'Steps');
    expect(_canSave(t), isFalse);
    expect(find.text(l.skillsWhenRequired), findsOneWidget);
    expect(
      t.widget<TRTextField>(find.byType(TRTextField).first).errorText,
      l.skillsLowercaseLettersDigitsAndDashes,
    );
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('skill input is locked while saving and the saved text becomes the baseline', (t) async {
    final session = await _mount(t, (s) => SkillEditor(session: s, id: 'skill'));
    final body = find.byType(EditableText).last;
    await _type(t, body, 'Revised');
    final pending = session.api.pending = Completer<void>();
    await t.tap(_saveButton());
    await t.pump();
    expect(t.widgetList<TRTextField>(find.byType(TRTextField)).map((f) => f.enabled), everyElement(isFalse));
    pending.complete();
    await t.pumpAndSettle();
    expect(session.api.skillSaves, ['Revised']);
    expect(t.widgetList<TRTextField>(find.byType(TRTextField)).map((f) => f.enabled), everyElement(isTrue));
    expect(_canSave(t), isFalse);
    await _type(t, body, 'Body');
    expect(_canSave(t), isTrue);
    await _type(t, body, 'Revised');
    expect(_canSave(t), isFalse);
    await t.pump(const Duration(seconds: 10));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('asset Save is an icon that follows edits, restoration and renames', (t) async {
    final draft = AssetDocuments({'a.txt': 'body'}, selected: 'a.txt');
    addTearDown(draft.dispose);
    var saves = 0;
    await _openAsset(t, draft, () async => saves++);
    expect(t.widget(_saveButton()), isA<TRIconButton>());
    expect(find.descendant(of: _saveButton(), matching: find.byIcon(LucideIcons.save)), findsOneWidget);
    expect(_canSave(t), isFalse);
    CodeLineEditingController code() => t.widget<CodeEditor>(find.byType(CodeEditor)).controller!;
    code().text = 'changed';
    await t.pumpAndSettle();
    expect(_canSave(t), isTrue);
    code().text = 'body';
    await t.pumpAndSettle();
    expect(_canSave(t), isFalse);
    // Edit under another name, restore the name, then restore the text.
    draft.put('b.txt', rename: true);
    await t.pumpAndSettle();
    code().text = 'changed';
    await t.pumpAndSettle();
    draft.put('a.txt', rename: true);
    await t.pumpAndSettle();
    expect(_canSave(t), isTrue);
    code().text = 'body';
    await t.pumpAndSettle();
    expect(_canSave(t), isFalse);
    await _shortcut(t);
    expect(saves, 0);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('asset save closes when complete but keeps content that arrived meanwhile', (t) async {
    final draft = AssetDocuments({'a.txt': 'body'}, selected: 'a.txt');
    addTearDown(draft.dispose);
    draft.replaceText('a.txt', 'first');
    var pending = Completer<void>();
    var closed = false;
    await _openAsset(t, draft, () => pending.future, onClosed: () => closed = true);
    await t.tap(_saveButton());
    await t.pump();
    expect(_canSave(t), isFalse);
    draft.put('late.txt', rename: false, content: 'imported');
    pending.complete();
    await t.pumpAndSettle();
    expect(closed, isFalse);
    expect(draft.files, {'a.txt': 'first', 'late.txt': 'imported'});
    expect(draft.changed('a.txt'), isFalse);
    expect(draft.changed('late.txt'), isTrue);
    expect(_canSave(t), isTrue);
    pending = Completer<void>()..complete();
    await t.tap(_saveButton());
    await t.pumpAndSettle();
    expect(closed, isTrue);
  });

  testWidgets('a failed asset save keeps the draft unsaved', (t) async {
    final draft = AssetDocuments({'a.txt': 'body'}, selected: 'a.txt');
    addTearDown(draft.dispose);
    draft.replaceText('a.txt', 'changed');
    await _openAsset(t, draft, () async => throw 'Save failed');
    await t.tap(_saveButton());
    await t.pumpAndSettle();
    expect(find.text('Save failed'), findsOneWidget);
    expect(draft.dirty, isTrue);
    expect(_canSave(t), isTrue);
    await t.pumpWidget(const SizedBox.shrink());
  });

  test('moving a file away and back restores the saved tree', () {
    final draft = AssetDocuments({'': 'body', 'docs/a.md': 'a'}, selected: 'docs/a.md', fixed: {''});
    addTearDown(draft.dispose);
    draft.put('a.md', rename: true);
    expect(draft.dirty, isTrue);
    draft.put('docs/a.md', rename: true);
    expect(draft.dirty, isFalse);
  });

  test('opening mixed line endings is not an edit', () {
    const text = 'one\r\ntwo\nthree';
    final draft = AssetDocuments({'a.txt': text}, selected: 'a.txt');
    addTearDown(draft.dispose);
    final code = draft.docs['a.txt']!.code;
    expect(draft.dirty, isFalse);
    expect(draft.files['a.txt'], text);
    final opened = code.text;
    code.text = 'other';
    expect(draft.dirty, isTrue);
    code.text = opened;
    expect(draft.dirty, isFalse);
  });
}
