import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/asset_documents.dart';
import 'package:unum_app/src/pages/skills_page.dart';
import 'package:unum_app/src/session.dart';

void main() {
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

  testWidgets('skill instructions scroll the form only when the editor cannot scroll farther', (
    tester,
  ) async {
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
    final editor = find.byType(CodeEditor);
    final form = Scrollable.of(tester.element(editor)).position;
    form.jumpTo(form.maxScrollExtent);
    await tester.pumpAndSettle();
    await tester.tap(editor);
    await tester.pumpAndSettle();
    final code = tester.widget<CodeEditor>(editor);
    expect(code.style!.fontFamilyFallback, contains(TRTypography.body.fontFamily));
    code.controller!.replaceSelection('one\ntwo');
    await tester.pumpAndSettle();
    await tester.drag(editor, const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(form.pixels, lessThan(form.maxScrollExtent - 50));
    form.jumpTo(form.maxScrollExtent);
    tester.widget<CodeEditor>(editor).controller!.text = 'line\n' * 60;
    await tester.pumpAndSettle();
    final inner = tester.widget<CodeEditor>(editor).scrollController!.verticalScroller;
    inner.jumpTo(200);
    await tester.pumpAndSettle();
    await tester.drag(editor, const Offset(0, 80));
    await tester.pumpAndSettle();
    expect(inner.offset, lessThan(200));
    expect(form.pixels, form.maxScrollExtent);
    inner.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.drag(editor, const Offset(0, 120));
    await tester.pumpAndSettle();
    expect(form.pixels, lessThan(form.maxScrollExtent - 50));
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
            child: SizedBox(width: 254, child: AssetContent(draft, expand: () {})),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byType(TRDocumentToolbar), matching: find.byType(TRMenu)),
      findsOneWidget,
    );
    expect(find.byType(TRToolbar), findsOneWidget);
    final title = find.descendant(of: find.byType(TRButton), matching: find.byType(Text)).first;
    expect(tester.getSize(title).width, greaterThan(40));
    expect(
      tester.getRect(find.byType(CodeEditor)).top - tester.getRect(find.byType(TRDocumentToolbar)).bottom,
      TRSpacing.small,
    );
    final code = tester.widget<CodeEditor>(find.byType(CodeEditor));
    code.controller!.replaceSelection('test');
    code.controller!.selectAll();
    await tester.pump();
    await tester.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Bold'));
    await tester.pump();
    expect(draft.files[''], '**test**');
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
        theme: TinyrackTheme.light(),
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
    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    expect(find.byType(TRToolbar), findsNothing);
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
