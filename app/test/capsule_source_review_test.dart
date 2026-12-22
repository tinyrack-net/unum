import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/capsule_source_review.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  test('aligns multiple edits, keeping old and new line numbers', () {
    expect(capsuleReviewDiff('a\nb\nc\nd', 'a\nx\nc\ny\nd'), [
      (old: 1, current: 1, text: 'a'),
      (old: 2, current: null, text: 'b'),
      (old: null, current: 2, text: 'x'),
      (old: 3, current: 3, text: 'c'),
      (old: null, current: 4, text: 'y'),
      (old: 4, current: 5, text: 'd'),
    ]);
  });
  test('large rewrites, deletion, creation and trailing newlines round trip', () {
    for (final (a, b) in [('x\n', null), (null, 'a\nb'), ('x', 'x\n'), ('old\n' * 1100, 'new\n' * 1100)]) {
      final rows = capsuleReviewDiff(a, b);
      expect(rows.where((r) => r.old != null).map((r) => r.text).join('\n'), a ?? '');
      expect(rows.where((r) => r.current != null).map((r) => r.text).join('\n'), b ?? '');
    }
  });
  Future<void> open(WidgetTester t, {bool mobile = false, bool comparison = true}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = mobile ? const Size(360, 740) : const Size(1100, 760);
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: mobile ? TinyrackTheme.dark() : TinyrackTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TRButton(
              onPressed: () => showCapsuleSourceReview(
                context,
                title: 'Demo',
                before: const {'app.js': 'const x = 1;\nend', 'public/old.js': 'gone', 'same.txt': 'same'},
                after: const {'app.js': 'const x = 2;\nend', 'public/new.js': 'added', 'same.txt': 'same'},
                comparison: comparison,
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('Open'));
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    await t.tap(find.text(label).first);
    await t.pumpAndSettle();
  }

  testWidgets('desktop tree, diff, code, matching lines and snapshot copy', (t) async {
    await open(t);
    expect(find.byType(TRSplitView), findsOneWidget);
    expect(find.text('const x = 1;'), findsOneWidget);
    expect(find.text('const x = 2;'), findsOneWidget);
    expect(find.text('same.txt'), findsNothing);
    await tap(t, 'All files');
    expect(find.text('same.txt'), findsOneWidget);
    await tap(t, 'Code');
    expect(find.text('const x = 1;'), findsNothing);
    await t.tap(find.byType(TRToolbarButton).first);
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'END');
    await t.pumpAndSettle();
    expect(find.text('const x = 2;'), findsNothing);
    expect(find.text('end'), findsOneWidget);
    expect(t.widget<TRCopyButton>(find.byType(TRCopyButton)).value, 'const x = 2;\nend');
    await tap(t, 'old.js');
    expect(t.widget<TRCopyButton>(find.byType(TRCopyButton)).value, 'gone');
  });
  testWidgets('compact dark review navigates back to files before dismissing', (t) async {
    await open(t, mobile: true);
    expect(find.byType(TRSplitView), findsNothing);
    expect(find.byType(TRCopyButton), findsNothing);
    await tap(t, 'new.js');
    expect(find.text('added'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('new.js'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('new.js'), findsNothing);
  });
  testWidgets('non-comparison view shows only current source', (t) async {
    await open(t, comparison: false);
    expect(find.text('old.js'), findsNothing);
    expect(find.text('Diff'), findsNothing);
    expect(find.text('const x = 2;'), findsOneWidget);
  });
}
