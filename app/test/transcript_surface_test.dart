import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/action_facts.dart';
import 'package:unum_app/src/chat/chat_layout.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/control_sizes.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';

void main() {
  testWidgets('transcript localizes the server model refusal in each language', (t) async {
    const refusal =
        'The model declined to respond for safety reasons. Review your request and the conversation context.';
    final session = AppSession.demo();
    addTearDown(session.dispose);
    for (final (tag, expected) in [
      ('en', refusal),
      ('ko', '모델이 안전 정책에 따라 응답을 거부했습니다. 요청 내용과 대화 맥락을 확인해 주세요.'),
      ('ja', 'モデルは安全上の理由から応答を拒否しました。リクエストの内容と会話の文脈を確認してください。'),
    ]) {
      await t.pumpWidget(
        MaterialApp(
          locale: Locale(tag),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: ReadOnlyTranscript(session: session, items: const [UserItem('Start'), ErrorItem(refusal)]),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(find.descendant(of: find.byType(TRAlert), matching: find.text(expected)), findsOneWidget);
    }
  });

  for (final width in [390.0, 1024.0]) {
    testWidgets('tool fields align and show literal values at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 800);
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.dark(),
          home: const Scaffold(
            body: Column(
              children: [
                ActionDetails(tool: 'env_read_file', arguments: {'path': 'docs/guide.md'}, output: 'Guide'),
                ActionDetails(
                  tool: 'browser_type',
                  arguments: {'ref': 3, 'text': 'sample-input'},
                  output: 'Done',
                ),
              ],
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      Finder text(String s) => find.text(s, findRichText: true);
      expect(text('Path'), findsOneWidget);
      expect(text('docs/guide.md'), findsOneWidget);
      expect(text('sample-input'), findsOneWidget);
      expect(t.getTopLeft(text('Element')).dy, t.getTopLeft(text('3')).dy);
      expect(t.getTopLeft(text('3')).dx, t.getTopLeft(text('sample-input')).dx);
      expect(t.widgetList<TRCodeBlock>(find.byType(TRCodeBlock)).map((b) => b.code), ['Guide', 'Done']);
      expect(find.byType(CopyIconButton), findsNWidgets(2));
      expect(text('Results'), findsNWidgets(2));
    });
    testWidgets('truncated code actions share a rail at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 800);
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.dark(),
          home: const Scaffold(body: CodeBlock(text: 'one\ntwo', maxLines: 1)),
        ),
      );
      await t.pumpAndSettle();
      final expand = t.getRect(find.byType(TRButton).first);
      final copy = t.getRect(find.byType(CopyIconButton));
      expect(copy.center.dy, expand.center.dy);
      expect(copy.left - expand.right, greaterThanOrEqualTo(TRLayoutGap.action));
      expect(copy.height, expand.height);
    });
    testWidgets('message, disclosure and reading rails at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 1000);
      addTearDown(t.view.reset);
      final session = AppSession.demo()..groupTools.value = false;
      addTearDown(session.dispose);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: ReadOnlyTranscript(
              session: session,
              items: const [
                UserItem('Start'),
                ToolItem(
                  'a',
                  'mcp__bifrost__executeToolCode',
                  {'code': 'result = []'},
                  ok: true,
                  output: 'ok',
                ),
                ToolItem('b', 'write', {}, ok: true, output: '  \n'),
                AssistantItem('# Title\n\nBody\n\n## Next'),
                UserItem('End'),
              ],
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final tools = find.byType(TRChatToolDisclosure);
      final copy = find.byType(CopyIconButton).first;
      final reply = find.byType(TRChatResponse).first;
      Rect rect(Finder f) => t.getRect(f);
      Finder text(String s) => find.text(s, findRichText: true);
      Rect glyph(Finder button) => rect(find.descendant(of: button, matching: find.byType(Icon)).first);
      expect(glyph(copy).right, rect(tools.first).right);
      final footer = find.descendant(of: reply, matching: find.byType(CopyIconButton));
      expect(glyph(footer).left, rect(text('Title')).left);
      expect(rect(copy).height, TRControlMetrics.heightOf(UnumSize.secondary(t.element(copy))));
      // Compact rows carry their own clearance inside the touch target.
      expect(rect(tools.first).top, rect(copy).bottom);
      expect(rect(tools.last).top, rect(tools.first).bottom);
      expect(rect(reply).top, rect(tools.last).bottom);
      expect(rect(text('Title')).left, rect(tools.first).left);
      expect(rect(text('Title')).top, rect(reply).top);
      expect(rect(text('Next')).top - rect(text('Body')).bottom, TRChatTypography.blockSpacing);
      expect(rect(find.byType(TRChatUserBubble).last).top - rect(reply).bottom, ChatLayout.betweenTurnsGap);
      await t.tapAt(rect(tools.first).center);
      await t.pumpAndSettle();
      expect(find.byType(TRDrawer), width < 600 ? findsOneWidget : findsNothing);
      expect(find.byType(TRDialog), findsNothing);
      expect(find.descendant(of: find.byType(ActionDetails), matching: text('Done')), findsNothing);
      List<TRCodeBlock> blocks() => t.widgetList<TRCodeBlock>(find.byType(TRCodeBlock)).toList();
      expect(blocks().map((b) => b.code), ['result = []', 'ok']);
      expect(blocks().first.language, 'python');
      expect(blocks().every((b) => b.wrap), isTrue);
      // Command and result share one block style and one text edge.
      expect(blocks().every((b) => b.inset && b.framed), isTrue);
      expect(rect(text('ok')).left, rect(text('result = []')).left);
      // Both copy commands sit on one rail, each beside the name of its block.
      final copyCode = find.bySemanticsLabel('Copy · Code');
      final copyResult = find.bySemanticsLabel('Copy · Results');
      expect(rect(copyCode).left, rect(copyResult).left);
      expect(rect(text('Code')).left, rect(text('Results')).left);
      expect(rect(copyCode).center.dy, closeTo(rect(text('Code')).center.dy, 1));
      expect(rect(copyResult).center.dy, closeTo(rect(text('Results')).center.dy, 1));
      final next = find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Next');
      if (width < 600) {
        expect(next, findsNothing);
        expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Previous'), findsNothing);
        expect(text('1 / 2'), findsNothing);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        await t.tap(tools.last);
        await t.pumpAndSettle();
        expect(text('2 / 2'), findsNothing);
      } else {
        expect(next, findsNothing);
        await t.tapAt(rect(tools.first).topLeft + const Offset(40, 14));
        await t.pumpAndSettle();
        await t.tap(tools.last);
        await t.pumpAndSettle();
        expect(t.widget<TRChatToolDisclosure>(tools.last).open, isTrue);
      }
      expect(blocks().map((b) => b.code), ['  \n']);
      expect(text('No output'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('a command shows where it ran in one line and keeps other input', (t) async {
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: const Scaffold(
          body: ActionDetails(
            tool: 'env_exec',
            arguments: {'cmd': 'echo "a"', 'env': 'desktop', 'cwd': '/work', 'timeout_sec': 60},
            output: 'exit code 1',
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('desktop · /work'), findsOneWidget);
    expect(find.text('60', findRichText: true), findsOneWidget);
    expect(find.text('echo "a"', findRichText: true), findsOneWidget);
    expect(find.text('exit code 1', findRichText: true), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets('a running call says so in the place of its result', (t) async {
    Future<void> show(String? output) => t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: ActionDetails(tool: 'shell', arguments: const {'command': 'make'}, output: output),
        ),
      ),
    );
    await show(null);
    expect(find.text('Running'), findsOneWidget);
    final top = t.getTopLeft(find.text('Results'));
    await show('built');
    await t.pumpAndSettle();
    expect(find.text('Running'), findsNothing);
    expect(find.text('built', findRichText: true), findsOneWidget);
    expect(t.getTopLeft(find.text('Results')), top);
  });

  testWidgets('long literal input and output are never shortened', (t) async {
    final output = List.generate(400, (i) => 'line $i').join('\n');
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: ActionDetails(
              tool: 'fetch',
              arguments: const {
                'headers': {'Authorization': 'Bearer literal'},
                'token': 'literal-token',
              },
              output: output,
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final codes = t.widgetList<TRCodeBlock>(find.byType(TRCodeBlock)).map((b) => b.code).toList();
    expect(codes.first, contains('Bearer literal'));
    expect(codes.last, output);
    expect(find.text('literal-token', findRichText: true), findsOneWidget);
  });
}
