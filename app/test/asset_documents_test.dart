import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:re_editor/re_editor.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/asset_documents.dart';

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
    expect(find.byType(TRMenu), findsOneWidget);
    final title = find.descendant(of: find.byType(TRButton), matching: find.byType(Text)).first;
    expect(tester.getSize(title).width, greaterThan(40));
    expect(
      tester.getRect(find.byType(CodeEditor)).top - tester.getRect(find.byType(TRDocumentToolbar)).bottom,
      TRSpacing.small,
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
