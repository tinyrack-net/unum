import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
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

  testWidgets('compact code previews preserve the complete text and expose the last line', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final source = List.generate(1500, (index) => 'line $index: output').join('\n');
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: CodeBlock(text: source, wrap: true)),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code.split('\n'),
      source.split('\n').take(10),
    );
    expect(tester.widget<CopyIconButton>(find.byType(CopyIconButton)).text, source);
    final block = tester.widget<TRCodeBlock>(find.byType(TRCodeBlock));
    expect(block.trailing, isNull);
    expect(
      tester.getCenter(find.byType(CopyIconButton)).dy,
      tester.getCenter(find.text('View full text')).dy,
    );
    await tester.tap(find.text('View full text'));
    await tester.pumpAndSettle();
    expect(find.text('line 0: output'), findsOneWidget);
    expect(find.text('line 1499: output'), findsNothing);
    final scroll = tester.state<ScrollableState>(
      find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)),
    );
    scroll.position.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text('line 1499: output'), findsOneWidget);
    await tester.tap(find.byIcon(LucideIcons.arrowLeft));
    await tester.pumpAndSettle();
    expect(find.byType(TRCodeBlock), findsOneWidget);
  });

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
