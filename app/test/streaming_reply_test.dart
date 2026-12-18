import 'package:agent_app/src/l10n/localization.dart';
import 'package:agent_app/src/chat/chat_markdown.dart';
import 'package:agent_app/src/chat/streaming_reply.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

void main() {
  Widget reply(String text, {bool done = false, bool reduce = false}) => MaterialApp(
    localizationsDelegates: appDelegates,
    theme: TinyrackTheme.light(),
    home: Scaffold(
      body: MediaQuery(
        data: MediaQueryData(disableAnimations: reduce),
        child: StreamingReply(
          text: text,
          streaming: !done,
          complete: done,
          progress: done ? null : const Text('Writing'),
        ),
      ),
    ),
  );

  String visible(WidgetTester tester) => tester.widget<ChatMarkdown>(find.byType(ChatMarkdown)).data;

  testWidgets('new deltas share one deadline and do not split emoji', (tester) async {
    await tester.pumpWidget(reply('안녕'));
    await tester.pumpWidget(reply('안녕👩‍💻하세요!'));
    await tester.pump(TRMotion.fast ~/ 2);
    expect(visible(tester), '안녕👩‍💻하세');
    const full = '안녕👩‍💻하세요! 반가워요';
    await tester.pumpWidget(reply(full));
    await tester.pumpWidget(reply(full, done: true));
    final height = tester.getSize(find.byType(TRChatResponse)).height;
    await tester.pump(TRMotion.fast ~/ 2);
    expect(visible(tester), full);
    expect(tester.widget<CopyIconButton>(find.byType(CopyIconButton)).text, full);
    expect(tester.getSize(find.byType(TRChatResponse)).height, height);
    await tester.pumpAndSettle();
  });

  testWidgets('history, reduced motion and bulk updates render immediately', (tester) async {
    await tester.pumpWidget(reply('History', done: true));
    expect(visible(tester), 'History');
    await tester.pumpWidget(reply('History text', reduce: true));
    expect(visible(tester), 'History text');
    final long = 'History text${'가' * 200}';
    await tester.pumpWidget(reply(long));
    expect(visible(tester), long);
    await tester.pumpWidget(reply('$long\n```dart\nfinal n = 1;\n```'));
    expect(visible(tester), endsWith('```'));
  });
}
