import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

void main() {
  Widget reply(
    String text, {
    bool latest = true,
    bool done = false,
    bool reduce = false,
    bool fresh = false,
  }) => MaterialApp(
    localizationsDelegates: appDelegates,
    theme: TinyrackTheme.light(),
    home: Scaffold(
      body: MediaQuery(
        data: MediaQueryData(disableAnimations: reduce),
        child: text.length >= 16000
            ? SelectionArea(
                child: SingleChildScrollView(
                  child: StreamingReply(
                    latest: latest,
                    fresh: fresh,
                    text: text,
                    streaming: !done,
                    complete: done,
                  ),
                ),
              )
            : StreamingReply(latest: latest, fresh: fresh, text: text, streaming: !done, complete: done),
      ),
    ),
  );

  testWidgets('only newly completed replies fade the action rail', (tester) async {
    final fade = find.descendant(of: find.byType(ReplyActions), matching: find.byType(Opacity)).first;
    double opacity() => tester.widget<Opacity>(fade).opacity;
    await tester.pumpWidget(reply('Live'));
    await tester.pumpWidget(reply('Live', done: true));
    expect(opacity(), 0);
    await tester.pump(TRMotion.slow ~/ 2);
    expect(opacity(), inExclusiveRange(0, 1));
    await tester.pump(TRMotion.slow);
    expect(opacity(), 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(reply('History', done: true));
    expect(opacity(), 1);
    await tester.pumpWidget(reply('Live', reduce: true));
    await tester.pumpWidget(reply('Live', reduce: true, done: true));
    expect(find.byType(CopyIconButton), findsOneWidget);
    expect(
      find.descendant(of: find.byType(ReplyActions), matching: find.byType(TweenAnimationBuilder<double>)),
      findsNothing,
    );
  });

  for (final density in TRUiDensity.values) {
    testWidgets('reading copy uses the same scale in streaming and finished replies at $density', (t) async {
      final touch = density == TRUiDensity.comfortable;
      for (final done in [false, true]) {
        await t.pumpWidget(
          TRUiDensityScope(
            density: density,
            child: reply('Reading copy', done: done),
          ),
        );
        await t.pumpAndSettle();
        final text = t.widget<RichText>(find.text('Reading copy', findRichText: true));
        double? size;
        void measure(InlineSpan span, double? inherited) {
          final current = span.style?.fontSize ?? inherited;
          if (span is TextSpan) {
            if (span.text?.contains('Reading copy') ?? false) size = current;
            for (final child in span.children ?? const <InlineSpan>[]) {
              measure(child, current);
            }
          }
        }

        measure(text.text, null);
        expect(size, touch ? 17 : 16);
      }
    });
    testWidgets('only visible actions take space at $density', (tester) async {
      Widget render(bool done) => TRUiDensityScope(
        density: density,
        child: reply('Final line', done: done),
      );
      await tester.pumpWidget(render(false));
      final rect = tester.getRect(find.byType(TRChatResponse));
      expect(find.byType(CopyIconButton), findsNothing);
      await tester.pumpWidget(render(true));
      expect(find.byType(CopyIconButton), findsOneWidget);
      final completed = tester.getRect(find.byType(TRChatResponse));
      expect(completed.height, greaterThan(rect.height));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(TRChatResponse)), completed);
    });
  }

  String visible(WidgetTester tester) => tester.widget<ChatMarkdown>(find.byType(ChatMarkdown)).data;

  testWidgets('compact code wraps a long single line without a reader', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final source = 'output ' * 3000;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(child: CodeBlock(text: source, wrap: true)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code, source);
    expect(tester.widget<CopyIconButton>(find.byType(CopyIconButton)).text, source);
    expect(find.text('View full text'), findsNothing);
    expect(tester.getSize(find.byType(TRCodeBlock)).height, greaterThan(844));
  });

  List<TextSpan> leaves(WidgetTester tester) {
    final spans = <TextSpan>[];
    final rich = tester.widget<RichText>(
      find.descendant(of: find.byType(StreamingReply), matching: find.byType(RichText)).first,
    );
    rich.text.visitChildren((s) {
      if (s is TextSpan && s.text != null) spans.add(s);
      return true;
    });
    return spans;
  }

  double alpha(TextSpan span) => span.style?.color?.a ?? 1;
  testWidgets('staggered opacity preserves graphemes, source and ongoing fades', (tester) async {
    await tester.pumpWidget(reply('안녕'));
    const chunk = '안녕👩‍💻하세요!';
    await tester.pumpWidget(reply(chunk));
    await tester.pump(const Duration(milliseconds: 60));
    expect(visible(tester), chunk);
    final spans = leaves(tester);
    expect(spans.map((s) => s.text), ['안녕', '👩‍💻', '하', '세', '요', '!']);
    expect(alpha(spans.first), 1);
    expect(alpha(spans[1]), inExclusiveRange(0, 1));
    expect(alpha(spans[2]), lessThan(alpha(spans[1])));
    expect(alpha(spans.last), 0);
    const full = '$chunk 반가워요';
    await tester.pumpWidget(reply(full));
    await tester.pumpWidget(reply(full, done: true));
    expect(alpha(leaves(tester)[1]), greaterThanOrEqualTo(alpha(spans[1])));
    final height = tester.getSize(find.byType(TRChatResponse)).height;
    expect(tester.widget<CopyIconButton>(find.byType(CopyIconButton)).text, full);
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(TRChatResponse)).height, height);
  });

  testWidgets('large bursts accelerate and settle within the reveal budget', (tester) async {
    await tester.pumpWidget(reply('시작'));
    final full = '시작${'가' * 80}';
    await tester.pumpWidget(reply(full));
    await tester.pump(const Duration(milliseconds: 60));
    final shown = leaves(tester).where((s) => alpha(s) > 0).length;
    expect(shown, inInclusiveRange(25, 40));
    await tester.pump(const Duration(milliseconds: 221));
    expect(tester.hasRunningAnimations, isFalse);
    expect(visible(tester), full);
  });

  testWidgets('first live delta fades but restored text and reduced motion do not', (tester) async {
    await tester.pumpWidget(reply('처음', fresh: true));
    await tester.pump(const Duration(milliseconds: 40));
    expect(alpha(leaves(tester).last), inExclusiveRange(0, 1));
    await tester.pumpWidget(reply('처음입니다', reduce: true));
    expect(leaves(tester).every((s) => alpha(s) == 1), isTrue);
    await tester.pumpWidget(reply('처음입니다'));
    expect(leaves(tester).every((s) => alpha(s) == 1), isTrue);
  });

  testWidgets('history never fades on late mount or while finishing the previous turn', (tester) async {
    await tester.pumpWidget(reply('이전', done: true, fresh: true, latest: false));
    await tester.pump(const Duration(milliseconds: 40));
    expect(leaves(tester).every((s) => alpha(s) == 1), isTrue);
    await tester.pumpWidget(reply('이전'));
    await tester.pumpWidget(reply('이전 답변'));
    await tester.pumpWidget(reply('이전 답변', done: true));
    await tester.pump(const Duration(milliseconds: 40));
    expect(leaves(tester).any((s) => alpha(s) < 1), isTrue);
    await tester.pumpWidget(reply('이전 답변', done: true, latest: false));
    expect(leaves(tester).every((s) => alpha(s) == 1), isTrue);
    expect(
      find.descendant(of: find.byType(StreamingReply), matching: find.byType(TweenAnimationBuilder<double>)),
      findsNothing,
    );
    await tester.pumpAndSettle();
  });

  testWidgets('switching renderers and caching blocks never replay earlier paragraphs', (tester) async {
    tester.view.physicalSize = const Size(2400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final prefix = '기존\n\n${'a' * 505}';
    await tester.pumpWidget(reply(prefix));
    for (final suffix in ['12345678', '12345678\n\n다음 문단']) {
      await tester.pumpWidget(reply('$prefix$suffix'));
      await tester.pump(const Duration(milliseconds: 40));
      expect(leaves(tester).map((s) => s.text).join(), '기존');
      expect(leaves(tester).every((s) => alpha(s) == 1), isTrue);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('a multiline burst does not replay the first paragraph', (tester) async {
    await tester.pumpWidget(reply('기존'));
    await tester.pumpWidget(reply('기존\n\n**새로** 도착한 문장입니다.'));
    await tester.pump(const Duration(milliseconds: 40));
    expect(leaves(tester).every((s) => alpha(s) == 1), isTrue);
    final last = tester
        .widgetList<RichText>(find.descendant(of: find.byType(ChatMarkdown), matching: find.byType(RichText)))
        .last;
    expect(last.text.toPlainText(), '새로 도착한 문장입니다.');
    final colors = <double>[];
    last.text.visitChildren((s) {
      if (s is TextSpan && s.text != null) colors.add(alpha(s));
      return true;
    });
    expect(colors.first, inExclusiveRange(0, 1));
    expect(colors.last, 0);
    await tester.pumpAndSettle();
  });

  testWidgets('split emoji stay intact when another delta arrives mid-fade', (tester) async {
    await tester.pumpWidget(reply('같이'));
    await tester.pumpWidget(reply('같이👩'));
    await tester.pump(const Duration(milliseconds: 30));
    await tester.pumpWidget(reply('같이👩‍💻해요'));
    expect(leaves(tester).map((s) => s.text), ['같이', '👩‍💻', '해', '요']);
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
    await tester.pump(TRMotion.normal + TRMotion.fast);
    expect(visible(tester), source);
    await tester.pumpAndSettle();
  });

  testWidgets('long prose skips Markdown until completion and preserves the source', (tester) async {
    final source = '일반 문장입니다. ' * 1700;
    await tester.pumpWidget(reply(source));
    expect(find.byType(ChatMarkdown), findsNothing);
    final body = find.text(source.trimRight(), findRichText: true);
    final style = TRChatTypography.body.copyWith(color: tester.element(body).tinyrackTheme.text);
    final rich = tester.widget<RichText>(body);
    expect(rich.text.style?.fontSize, style.fontSize);
    expect(rich.text.style?.color, style.color);
    expect(rich.selectionRegistrar, isNotNull);
    final full = '$source끝  ';
    await tester.pumpWidget(reply(full));
    expect(find.text(full.trimRight(), findRichText: true), findsOneWidget);
    expect(find.byType(ChatMarkdown), findsNothing);
    await tester.pumpWidget(reply(full, done: true));
    await tester.pump(TRMotion.normal + TRMotion.fast);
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

  for (final entry in {
    'code': '```dart\n${'final n = 1;\n' * 1300}',
    'table': '| A | B |\n|---|---|\n${'| ${'cell ' * 100} | value |\n' * 33}',
    'HTML': '<div>\n${'example text ' * 1300}',
    'inline': '**${'example text ' * 2000}',
  }.entries) {
    testWidgets('large ${entry.key} previews skip parsing and finish with exact Markdown', (tester) async {
      var source = entry.value;
      for (final delta in ['', 'more', '👩‍💻']) {
        source += delta;
        await tester.pumpWidget(reply(source, fresh: true));
        expect(find.byType(ChatMarkdown), findsNothing);
        expect(find.text(source, findRichText: true), findsOneWidget);
        expect(leaves(tester).every((span) => alpha(span) == 1), isTrue);
      }
      final full = '$source\n```\n\nDone  ';
      await tester.pumpWidget(reply(full, done: true));
      expect(visible(tester), full);
      expect(
        tester.widgetList<CopyIconButton>(find.byType(CopyIconButton)).map((b) => b.text),
        contains(full),
      );
      await tester.pumpAndSettle();
    });
  }

  final table = '| A | B |\n|---|---|\n${'| sample | value |\n' * 32}\n';
  for (final reduce in [false, true]) {
    testWidgets('keeps table elements through completion and next turn (reduce: $reduce)', (tester) async {
      final source = '${table * 26}Final';
      await tester.pumpWidget(reply(source, reduce: reduce));
      final blocks = find.byType(ChatMarkdown);
      final first = tester.element(blocks.first);
      final full = '$source text';
      for (final latest in [true, false]) {
        await tester.pumpWidget(reply(full, latest: latest, done: true, reduce: reduce));
        await tester.pumpAndSettle();
        expect(tester.element(blocks.first), same(first));
        expect(tester.widgetList<ChatMarkdown>(blocks).map((w) => w.data).join(), full);
        expect(tester.widget<CopyIconButton>(find.byType(CopyIconButton)).text, full);
      }
      await tester.pumpWidget(reply('Replacement', done: true));
      expect(visible(tester), 'Replacement');
    });
  }

  testWidgets('final table preview becomes Markdown even with an oversized unsplit tail', (tester) async {
    final source = '${table}Next\n\n| A | B |\n|---|---|\n${'| ${'cell ' * 120} | value |\n' * 30}';
    await tester.pumpWidget(reply(source));
    expect(visible(tester), table);
    await tester.pumpWidget(reply(source, done: true));
    await tester.pumpAndSettle();
    expect(tester.widgetList<ChatMarkdown>(find.byType(ChatMarkdown)).map((w) => w.data).join(), source);
  });

  testWidgets('a late reference definition or fence uses the complete table document', (tester) async {
    final source = '${table * 26}See [ref].\n\n';
    for (final suffix in ['[ref]: https://example.org', '```dart\ncode\n```', '<div>example</div>']) {
      await tester.pumpWidget(reply(source));
      await tester.pumpWidget(reply('$source$suffix', done: true));
      await tester.pumpAndSettle();
      expect(visible(tester), '$source$suffix');
    }
  });

  testWidgets('oversized tail keeps the cached prefix and resets on rewrite', (tester) async {
    final prefix = '${'intro ' * 100}\n\n';
    final source = '${prefix}Example\n\n~~~\n${'line\n' * 3300}';
    await tester.pumpWidget(reply(source));
    final first = tester.widget<ChatMarkdown>(find.byType(ChatMarkdown));
    expect(first.data, prefix);
    await tester.pumpWidget(reply('${source}more'));
    expect(tester.widget<ChatMarkdown>(find.byType(ChatMarkdown)), same(first));
    await tester.pumpWidget(reply('rewritten'));
    expect(visible(tester), 'rewritten');
    await tester.pumpAndSettle();
  });
}
