import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  for (final lang in ['ko', 'en', 'ja']) {
    testWidgets('$lang: starter edits a draft, never sends or overwrites it', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(320, 640);
      addTearDown(t.view.reset);
      final s = Scenario.find('chat.new')!.create();
      addTearDown(s.dispose);
      await t.pumpWidget(
        LocaleScope(
          notifier: LocaleController.preview(Locale(lang)),
          child: UnumApp(session: s),
        ),
      );
      await t.pumpAndSettle();
      final composer = find.byType(TRChatComposer);
      final l = t.element(composer).l10n;
      final controller = t.widget<TRChatComposer>(composer).controller!;
      final before = s.conversations!.length;
      for (final (label, prompt) in [
        (l.chatPlan, l.chatPlanPrompt),
        (l.chatPolish, l.chatPolishPrompt),
        (l.chatIdeas, l.chatIdeasPrompt),
      ]) {
        final button = find.widgetWithText(TRButton, label);
        final stale = t.widget<TRButton>(button).onPressed!;
        await t.tap(button);
        await t.pumpAndSettle();
        expect(controller.text, prompt);
        expect(controller.selection.extentOffset, prompt.length);
        expect(t.widget<TRChatComposer>(composer).focusNode!.hasFocus, isTrue);
        expect(button, findsNothing);
        const composing = TextEditingValue(
          text: '내가 쓰던 글',
          composing: TextRange(start: 6, end: 7),
          selection: TextSelection.collapsed(offset: 7),
        );
        controller.value = composing;
        stale();
        await t.pump();
        expect(controller.value, composing);
        controller.clear();
        await t.pumpAndSettle();
        expect(button, findsOneWidget);
        expect(s.conversations!.length, before);
      }
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('project keeps folder-specific prompts and names the scope', (t) async {
    final s = DemoSession('chat.activity', '/p/workspace', AppStage.ready);
    s.activity.seed([]);
    addTearDown(s.dispose);
    await t.pumpWidget(
      LocaleScope(
        notifier: LocaleController.preview(const Locale('ko')),
        child: UnumApp(session: s),
      ),
    );
    await t.pumpAndSettle();
    final composer = find.byType(TRChatComposer);
    final l = t.element(composer).l10n;
    expect(find.text(l.chatProjectScope('Workspace')), findsOneWidget);
    expect(find.text(l.chatPlan), findsNothing);
    await t.tap(find.text(l.chatGetOriented));
    await t.pumpAndSettle();
    expect(t.widget<TRChatComposer>(composer).controller!.text, l.chatSummarizeThisProjectAndItsInstructions);
    expect(find.text(l.chatProjectScope('Workspace')), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
