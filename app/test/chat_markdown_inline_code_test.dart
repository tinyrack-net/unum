import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';

void main() {
  for (final dark in [false, true]) {
    testWidgets('inline code tint preserves selection contrast (dark: $dark)', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
          home: const Scaffold(
            body: SelectionArea(child: ChatMarkdown('before `code` after', transcript: true)),
          ),
        ),
      );
      final text = tester.widget<RichText>(find.text('before code after', findRichText: true));
      final span = text.text.getSpanForPosition(const TextPosition(offset: 8))!;
      final tint = span.style!.backgroundColor!;
      expect(tint.a, greaterThan(0));
      expect(tint.a, lessThan(0.5));
    });
  }
}
