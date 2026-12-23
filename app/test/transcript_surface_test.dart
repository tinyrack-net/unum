import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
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
                ToolItem('a', 'read', {}, ok: true, output: 'ok'),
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
      expect(rect(copy).right, rect(tools.first).right);
      expect(rect(copy).height, TRControlMetrics.heightOf(UnumSize.secondary(t.element(copy))));
      expect(rect(tools.first).top - rect(copy).bottom, ChatLayout.withinTurnGap);
      expect(rect(tools.last).top, rect(tools.first).bottom);
      expect(rect(reply).top - rect(tools.last).bottom, ChatLayout.withinTurnGap);
      expect(rect(text('Title')).left, rect(tools.first).left);
      expect(rect(text('Title')).top, rect(reply).top);
      expect(rect(text('Next')).top - rect(text('Body')).bottom, TRChatTypography.blockSpacing);
      expect(rect(find.byType(TRChatUserBubble).last).top - rect(reply).bottom, ChatLayout.betweenTurnsGap);
      for (final tool in [tools.first, tools.last]) {
        await t.tapAt(rect(tool).center);
        await t.pumpAndSettle();
      }
      expect(find.byType(TRCodeBlock), findsNothing);
      expect(find.text('Technical details'), findsNWidgets(2));
      expect(find.text('View output'), findsOneWidget);
      await t.tap(find.text('View output'));
      await t.pumpAndSettle();
      for (final button in [find.text('Technical details').first, find.text('Technical details').last]) {
        await t.ensureVisible(button);
        await t.pumpAndSettle();
        await t.tap(button);
        await t.pumpAndSettle();
      }
      expect(find.byType(TRCodeBlock), findsNWidgets(3));
      expect(find.bySemanticsLabel('Copy · Arguments'), findsNWidgets(2));
      expect(find.bySemanticsLabel('Copy · Results'), findsOneWidget);
    });
  }
}
