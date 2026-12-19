import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/markdown_draft.dart';

void main() {
  testWidgets('narrow transcript keeps long code, paths and wide tables scrollable', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 568));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final token = 'abcdefghij' * 100;
    final data = [
      '경로: `C:\\Users\\$token\\file.txt`',
      'https://example.test/$token',
      '| Name | Detail | Value |\n| --- | --- | --- |\n| $token | $token | $token |',
      '```text\n$token\n```',
      'End of reply',
    ].join('\n\n');
    await tester.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.dark(),
        localizationsDelegates: appDelegates,
        home: Scaffold(body: SingleChildScrollView(child: ChatMarkdown(data))),
      ),
    );
    await tester.pumpAndSettle();
    final end = find.text('End of reply', findRichText: true);
    await tester.ensureVisible(end);
    await tester.pumpAndSettle();
    expect(tester.getBottomRight(end).dy, lessThanOrEqualTo(568));
    expect(tester.takeException(), isNull);
  });

  for (final existing in [false, true]) {
    testWidgets('${existing ? 'Saved' : 'New'} draft preserves Markdown across mode changes', (tester) async {
      final controller = TextEditingController(text: existing ? '# Saved' : '');
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: TinyrackTheme.light(),
          localizationsDelegates: appDelegates,
          home: Scaffold(
            body: MarkdownDraft(
              controller: controller,
              initiallyPreview: existing,
              minLines: 3,
              placeholder: 'Body',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      if (existing) {
        expect(find.byType(ChatMarkdown), findsOneWidget);
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
      }
      const draft = '# Title\n\n**unsaved**\n';
      await tester.enterText(find.byType(EditableText), draft);
      await tester.tap(find.text('Preview'));
      await tester.pumpAndSettle();
      expect(tester.widget<ChatMarkdown>(find.byType(ChatMarkdown)).data, draft);
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, draft);
    });
  }
}
