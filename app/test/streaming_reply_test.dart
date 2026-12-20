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
        child: text.length >= 16000
            ? SelectionArea(
                child: SingleChildScrollView(
                  child: StreamingReply(text: text, streaming: !done, complete: done),
                ),
              )
            : StreamingReply(text: text, streaming: !done, complete: done),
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
  testWidgets('streaming retains prior paragraphs and never splits fenced code', (tester) async {
    tester.view.physicalSize = const Size(1200, 2200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final prefix = '${'본문 ' * 180}\n\n';
    final source = '${prefix}Example\n\n```txt\n${'a' * 400}\n\ninside\n```';
    await tester.pumpWidget(reply(source));
    final first = tester.widgetList<ChatMarkdown>(find.byType(ChatMarkdown)).toList();
    expect(first.map((e) => e.data), [prefix, source.substring(prefix.length)]);
    await tester.pumpWidget(reply('$source\n\n다음'));
    final next = tester.widgetList<ChatMarkdown>(find.byType(ChatMarkdown));
    expect(identical(first.first, next.first), isTrue);
    expect(next.map((e) => e.data).join(), '$source\n\n다음');
    await tester.pumpWidget(reply(source, done: true));
    expect(visible(tester), source);
    await tester.pumpAndSettle();
  });

  testWidgets('long prose skips Markdown until completion and preserves the source', (tester) async {
    final source = '일반 문장입니다. ' * 1700;
    await tester.pumpWidget(reply(source));
    expect(find.byType(ChatMarkdown), findsNothing);
    final body = find.text(source.trimRight());
    final style = TRChatTypography.body.copyWith(color: tester.element(body).tinyrackTheme.text);
    expect(tester.widget<Text>(body).style, style);
    final rich = find.descendant(of: body, matching: find.byType(RichText));
    expect(tester.widget<RichText>(rich).selectionRegistrar, isNotNull);
    final full = '$source끝  ';
    await tester.pumpWidget(reply(full));
    expect(find.text(full.trimRight()), findsOneWidget);
    expect(find.byType(ChatMarkdown), findsNothing);
    await tester.pumpWidget(reply(full, done: true));
    expect(visible(tester), full);
    expect(tester.widget<CopyIconButton>(find.byType(CopyIconButton)).text, full);
    await tester.pumpAndSettle();
  });

  testWidgets('long prose falls back for syntax, split autolinks and prefix rewrites', (tester) async {
    final prose = 'word ' * 3300;
    await tester.pumpWidget(reply('${prose}ww'));
    expect(find.byType(ChatMarkdown), findsNothing);
    for (final suffix in [
      'www.example.org',
      'https://example.org',
      'a@b.com',
      '`code`',
      '**bold**',
      '[link](url)',
      '&amp;',
    ]) {
      await tester.pumpWidget(reply('$prose$suffix'));
      expect(visible(tester), '$prose$suffix');
    }
    await tester.pumpWidget(reply('    $prose'));
    expect(visible(tester), '    $prose');
    await tester.pumpWidget(reply(prose));
    expect(find.byType(ChatMarkdown), findsNothing);
  });

  testWidgets('a split reference definition invalidates previously cached blocks', (tester) async {
    final source = '${'text ' * 120}\n\n[ref]';
    await tester.pumpWidget(reply(source));
    expect(find.byType(ChatMarkdown), findsNWidgets(2));
    final full = '$source: https://example.org';
    await tester.pumpWidget(reply(full));
    expect(visible(tester), full);
    await tester.pumpWidget(reply(source));
    expect(find.byType(ChatMarkdown), findsNWidgets(2));
  });
}
