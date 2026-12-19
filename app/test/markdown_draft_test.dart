import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/markdown_draft.dart';

void main() {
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
