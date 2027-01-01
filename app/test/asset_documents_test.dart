import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/asset_documents.dart';
import 'package:unum_app/src/pages/skills_page.dart';
import 'package:unum_app/src/session.dart';

Future<void> _cancelDiscard(WidgetTester tester) async {
  await tester.tap(find.descendant(of: find.byType(TREditor), matching: find.text('Cancel')));
  await tester.pumpAndSettle();
  expect(find.text('Discard changes?'), findsOneWidget);
  await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Cancel')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('asset header Back handles clean and dirty drafts on the first tap with IME open', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetViewInsets);
    final draft = AssetDocuments({'a.md': 'body'}, selected: 'a.md');
    addTearDown(draft.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: const Text('Home'),
      ),
    );
    for (final dirty in [false, true]) {
      if (dirty) draft.put('new.md', rename: false);
      expect(draft.dirty, dirty);
      final closed = openAssetEditor(
        t.element(find.text('Home')),
        draft,
        'Editor',
        () async {},
        confirmExit: true,
      );
      await t.pumpAndSettle();
      t.view.viewInsets = const FakeViewPadding(bottom: 280);
      await t.pumpAndSettle();
      await t.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Back'));
      await t.pumpAndSettle();
      if (dirty) {
        expect(find.text('Discard changes?'), findsOneWidget);
        await t.tap(find.text('Discard'));
        await t.pumpAndSettle();
      }
      expect(find.text('Home'), findsOneWidget);
      await closed;
      t.view.resetViewInsets();
    }
  });

  test('instructions stay outside the path namespace and cannot be moved', () {
    final draft = AssetDocuments({'': 'body', 'docs/a.md': 'content'}, selected: '', fixed: {''});
    addTearDown(draft.dispose);
    for (final path in [
      'SKILL.md',
      'skill.MD/sub',
      '../bad',
      '/root',
      'docs',
      'docs/a.md/sub',
      'docs/a.md',
    ]) {
      expect(draft.valid(path, rename: false), isFalse, reason: path);
    }
    draft.remove();
    draft.put('moved.md', rename: true);
    expect(draft.dirty, isFalse);
    draft.select('docs/a.md');
    draft.put('notes/b.md', rename: true);
    expect(draft.files, {'': 'body', 'notes/b.md': 'content'});
    expect(draft.dirty, isTrue);
    draft.markSaved(draft.files);
    expect(draft.dirty, isFalse);
  });

  testWidgets('folder creation is independent of file creation, selection and save', (tester) async {
    final draft = AssetDocuments({'': 'body', 'old/guide.md': 'text'}, selected: 'old/guide.md', fixed: {''});
    addTearDown(draft.dispose);
    expect(draft.createFolder('old/empty'), isTrue);
    expect(draft.selected, 'old/guide.md');
    expect(draft.files, {'': 'body', 'old/guide.md': 'text'});
    expect(draft.dirty, isTrue);
    for (final path in ['old', 'old/empty', 'old/guide.md/child', 'SKILL.md', 'a/../b', 'a//b', '']) {
      expect(draft.createFolder(path), isFalse, reason: path);
    }
    expect(draft.valid('old/empty', rename: false), isFalse);
    draft.markSaved(draft.files, directories: draft.directories);
    expect(draft.dirty, isFalse);
    final reopened = AssetDocuments(draft.files, directories: draft.directories, selected: '', fixed: {''});
    addTearDown(reopened.dispose);
    expect(reopened.folders, {'old/', 'old/empty/'});
    reopened.put('old/empty/guide.md', rename: false);
    reopened.removeEmptyFolder('old/empty');
    expect(reopened.directories, ['old/empty']);
    reopened.remove();
    expect(reopened.emptyFolder('old/empty'), isTrue);
    reopened.removeEmptyFolder('old/empty');
    expect(reopened.directories, isEmpty);
    reopened.remove('old/guide.md');
    expect(reopened.emptyFolder('old'), isTrue);
    await tester.pump();
  });

  testWidgets('renaming protects edits but allows cancelling a restored path', (tester) async {
    final draft = AssetDocuments({'a.txt': 'body'}, selected: 'a.txt');
    addTearDown(draft.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: AssetContent(draft)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: find.byType(TRDocumentToolbar), matching: find.byType(TRMenu)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename or move'));
    await tester.pumpAndSettle();
    final input = find.descendant(of: find.byType(TREditor), matching: find.byType(EditableText));
    await tester.enterText(input, 'b.txt');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Discard changes?'), findsOneWidget);
    await tester.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text('Cancel')));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(input).controller.text, 'b.txt');
    await tester.enterText(input, 'a.txt');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(TREditor), findsNothing);
    expect(draft.files, {'a.txt': 'body'});
  });

  testWidgets('empty folder dialog only asks for the folder name and uses compact rows', (tester) async {
    final draft = AssetDocuments({'': 'body', 'refs/a.md': 'a', 'refs/b.md': 'b'}, selected: '', fixed: {''});
    addTearDown(draft.dispose);
    await tester.binding.setSurfaceSize(const Size(1300, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: AssetContent(draft)),
      ),
    );
    await tester.pumpAndSettle();
    final gap = tester.getCenter(find.text('b.md')).dy - tester.getCenter(find.text('a.md')).dy;
    expect(gap, TRControlMetrics.heightOf(TRUiSize.md));
    await tester.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'New folder'));
    await tester.pumpAndSettle();
    final input = find.descendant(of: find.byType(TRDialog), matching: find.byType(EditableText));
    expect(input, findsOneWidget);
    await tester.enterText(input, '..');
    await tester.pumpAndSettle();
    await _cancelDiscard(tester);
    expect(tester.widget<EditableText>(input).controller.text, '..');
    expect(draft.directories, isEmpty);
    await tester.enterText(input, 'empty');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(find.text('empty'), findsOneWidget);
    expect(draft.directories, ['empty']);
    expect(draft.files.length, 3);
    expect(draft.selected, '');
  });

  testWidgets('context actions target the chosen file without deleting the active draft', (tester) async {
    final draft = AssetDocuments(
      {'': 'body', 'a.txt': 'original', 'b.txt': 'keep'},
      selected: '',
      fixed: {''},
    );
    addTearDown(draft.dispose);
    draft.put('notes/a.md', rename: true, from: 'a.txt');
    expect(draft.files['notes/a.md'], 'original');
    draft.remove('b.txt');
    expect(draft.selected, 'notes/a.md');
    draft.remove('');
    draft.replaceBody('revised');
    await tester.pump();
    expect(draft.files, {'': 'revised', 'notes/a.md': 'original'});
    expect(draft.dirty, isTrue);
    for (final p in [
      'C:/bad.txt',
      'bad\n.txt',
      'notes',
      'notes/a.md/sub.txt',
      'SKILL.md',
      '${'a' * 1024}.txt',
    ]) {
      expect(draft.valid(p, rename: false), isFalse, reason: p);
    }
  });

  testWidgets('long press shows per-file commands, split preview follows edits', (tester) async {
    final draft = AssetDocuments({'': 'body', 'guide.md': 'original'}, selected: '', fixed: {''});
    addTearDown(draft.dispose);
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: AssetContent(draft)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('guide.md'));
    await tester.pumpAndSettle();
    expect(draft.selected, 'guide.md');
    await tester.longPress(find.text('guide.md').first);
    await tester.pumpAndSettle();
    expect(find.text('Duplicate'), findsOneWidget);
    await tester.tapAt(const Offset(1300, 850));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Side by side'));
    await tester.pumpAndSettle();
    expect(find.byType(TRSplitView), findsNWidgets(2));
    final code = tester.widget<CodeEditor>(find.byType(CodeEditor));
    code.controller!.text = 'changed content';
    await tester.pumpAndSettle();
    expect(find.text('changed content', findRichText: true), findsWidgets);
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.byType(TRSplitView), findsOneWidget);
  });

  testWidgets('invalid skill metadata disables Save and keeps the draft', (t) async {
    final session = AppSession();
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: SkillEditor(session: session, id: 'new'),
        ),
      ),
    );
    await t.pumpAndSettle();
    final fields = find.byType(EditableText);
    EditableText field(int index) => t.widget<EditableText>(fields.at(index));
    bool canSave() =>
        t
            .widget<TRIconButton>(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Save'))
            .onPressed !=
        null;

    await t.enterText(fields.last, 'Keep these steps');
    await t.enterText(fields.first, 'report-');
    await t.pumpAndSettle();
    expect(canSave(), isFalse);
    expect(field(0).focusNode.hasFocus, isTrue);
    expect(find.textContaining('Describe when to use'), findsOneWidget);
    await t.enterText(fields.first, 'pdf-report');
    await t.enterText(fields.at(1), '   ');
    await t.pumpAndSettle();
    expect(canSave(), isFalse);
    expect(field(1).focusNode.hasFocus, isTrue);
    await t.enterText(fields.at(1), '🍎' * 1025);
    await t.pumpAndSettle();
    expect(find.textContaining('Describe when to use'), findsOneWidget);
    await t.enterText(fields.at(1), '🍎' * 1024);
    await t.pumpAndSettle();
    expect(find.textContaining('Describe when to use'), findsNothing);
    expect(canSave(), isTrue);
    expect(field(2).controller.text, 'Keep these steps');
  });

  testWidgets('skills are one growing form and keep text across reference edits', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 780);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final session = AppSession();
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: TRUiDensityScope(
            density: TRUiDensity.comfortable,
            child: SkillEditor(session: session, id: 'new'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final fields = find.byType(EditableText);
    expect(fields, findsNWidgets(3));
    expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Show more'), findsNothing);
    expect(find.byType(CodeEditor), findsNothing);
    expect(find.byType(TRSplitView), findsNothing);
    expect(find.text('SKILL.md'), findsNothing);
    expect(find.text('Download saved ZIP'), findsNothing);
    expect(find.text('Delete skill'), findsNothing);
    final before = tester.getSize(fields.last);
    final body = List.filled(18, '지침').join('\n');
    await tester.enterText(fields.last, body);
    await tester.pumpAndSettle();
    expect(tester.getSize(fields.last).height, greaterThan(before.height));
    final add = find.text('Add reference file');
    final target = find.widgetWithText(TRNavigationRow, 'Add reference file');
    expect(tester.widget<TRNavigationRow>(target).disclosure, isFalse);
    final glyph = find.descendant(of: target, matching: find.byType(Icon)).first;
    final rail = tester.getTopLeft(find.text('Instructions')).dx;
    expect(tester.getTopLeft(glyph).dx, greaterThan(tester.getTopRight(add).dx));
    expect(tester.getTopLeft(add).dx, closeTo(rail, .01));
    expect(tester.getRect(target).width, tester.getRect(find.byType(TRSettingsForm).last).width);
    await tester.ensureVisible(add);
    await tester.pumpAndSettle();
    await tester.tap(add);
    await tester.pumpAndSettle();
    final dialog = find.descendant(of: find.byType(TRDialog), matching: fields);
    await tester.enterText(dialog.last, 'draft body');
    await tester.pumpAndSettle();
    await _cancelDiscard(tester);
    expect(tester.widget<EditableText>(dialog.last).controller.text, 'draft body');
    await tester.enterText(dialog.last, '');
    await tester.enterText(dialog.first, 'SKILL.md');
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.byType(TRDialog), findsOneWidget);
    await _cancelDiscard(tester);
    expect(tester.widget<EditableText>(dialog.first).controller.text, 'SKILL.md');
    await tester.enterText(dialog.first, 'examples/guide');
    await tester.enterText(dialog.last, '안녕');
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('examples/guide.md'), findsOneWidget);
    expect(tester.widget<TRDisclosureRow>(find.byType(TRDisclosureRow)).open, isTrue);
    expect(tester.getTopLeft(find.text('Reference files')).dx, closeTo(rail, .01));
    expect(tester.getTopLeft(add).dx, closeTo(rail, .01));
    expect(find.text(body), findsOneWidget);
  });

  testWidgets('skill tree stays put across first add and last removal and shares Markdown mode', (
    tester,
  ) async {
    final draft = AssetDocuments({'': 'body'}, selected: '', fixed: {''});
    addTearDown(draft.dispose);
    await tester.binding.setSurfaceSize(const Size(1300, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: AssetContent(draft)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TRSplitView), findsOneWidget);
    final editor = find.byType(CodeEditor);
    final original = tester.getRect(editor);
    draft.togglePreview();
    draft.put('guide.md', rename: false, content: '# Guide');
    await tester.pumpAndSettle();
    expect(tester.getRect(editor), original);
    draft.togglePreview();
    draft.select('');
    await tester.pumpAndSettle();
    expect(editor, findsNothing);
    draft.togglePreview();
    draft.select('guide.md');
    draft.remove();
    await tester.pumpAndSettle();
    expect(tester.getRect(editor), original);
    expect(draft.files, {'': 'body'});
  });

  testWidgets('narrow touch editor keeps the filename and moves secondary actions into overflow', (
    tester,
  ) async {
    final draft = AssetDocuments({'': '', 'docs/sample.md': '# Example'}, selected: '', fixed: {''});
    addTearDown(draft.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: TRUiDensityScope(
            density: TRUiDensity.comfortable,
            child: SizedBox(width: 254, child: AssetContent(draft)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byType(TRDocumentToolbar), matching: find.byType(TRMenu)),
      findsOneWidget,
    );
    // The tool rail is always present below the text, even unfocused.
    final rail = find.byType(TRViewerToolbar);
    expect(rail, findsOneWidget);
    final title = find.descendant(of: find.byType(TRButton), matching: find.byType(Text)).first;
    expect(tester.getSize(title).width, greaterThan(40));
    final editor = tester.getRect(find.byType(CodeEditor));
    expect(
      editor.top - tester.getRect(find.byType(TRDocumentToolbar)).bottom,
      TRSpacing.of(tester.element(rail)).sm,
    );
    // The rail, with its top rule, meets the text without a gap.
    expect(tester.getRect(rail).top, editor.bottom);
    final code = tester.widget<CodeEditor>(find.byType(CodeEditor));
    code.controller!.replaceSelection('test');
    code.controller!.selectAll();
    await tester.pump();
    final bold = find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Bold');
    expect(tester.getSemantics(bold), isSemantics(isSelected: false));
    await tester.tap(bold);
    await tester.pump();
    expect(draft.files[''], '**test**');
    expect(tester.getSemantics(bold), isSemantics(isSelected: true));
    expect(code.controller!.selectedText, 'test');
    expect(code.focusNode!.hasFocus, isTrue);
    code.focusNode!.unfocus();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop shortcuts, file references and preview preserve the same draft', (tester) async {
    final draft = AssetDocuments({'': '', 'docs/test.md': '# Hi'}, selected: '', fixed: {''});
    addTearDown(draft.dispose);
    await tester.binding.setSurfaceSize(const Size(1300, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light().copyWith(platform: TargetPlatform.windows),
        home: Scaffold(body: AssetContent(draft)),
      ),
    );
    await tester.pumpAndSettle();
    final code = tester.widget<CodeEditor>(find.byType(CodeEditor));
    code.controller!.replaceSelection('text');
    code.controller!.selectAll();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(draft.files[''], '**text**');
    await tester.tap(find.byTooltip('Insert file reference'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('docs/test.md'));
    await tester.pumpAndSettle();
    expect(draft.files[''], '**[text](docs/test.md)**');
    final rail = tester.getRect(find.byType(TRViewerToolbar));
    final body = tester.getRect(find.byType(CodeEditor));
    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    // Preview keeps the rail in place with formatting disabled, and the
    // rendered text takes the editor's rect.
    expect(tester.getRect(find.byType(TRViewerToolbar)), rail);
    expect(
      tester
          .widget<TRToolbarButton>(
            find.ancestor(of: find.byTooltip('Bold (Ctrl+B)'), matching: find.byType(TRToolbarButton)),
          )
          .onPressed,
      isNull,
    );
    expect(
      tester.getRect(
        find.ancestor(of: find.byType(ChatMarkdown), matching: find.byType(SingleChildScrollView)).first,
      ),
      body,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('source drafts and selection survive switching to protected manifest', (tester) async {
    final draft = AssetDocuments(
      {'capsule.json': '{}', 'src/main.js': 'return 1;'},
      selected: 'src/main.js',
      fixed: {'capsule.json'},
      locked: {'capsule.json'},
    );
    addTearDown(draft.dispose);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: AssetContent(draft)),
      ),
    );
    await tester.pumpAndSettle();
    CodeEditor source() => tester.widget<CodeEditor>(find.byType(CodeEditor));
    final controller = source().controller!;
    controller.text = 'return 2;';
    await tester.pump();
    draft.select('capsule.json');
    await tester.pumpAndSettle();
    expect(source().readOnly, isTrue);
    draft.remove();
    expect(draft.files['capsule.json'], '{}');
    draft.select('src/main.js');
    await tester.pumpAndSettle();
    expect(source().controller, same(controller));
    expect(draft.files['src/main.js'], 'return 2;');
    draft.remove();
    await tester.pumpAndSettle();
    expect(source().readOnly, isTrue);
    expect(tester.takeException(), isNull);
  });
}
