import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    testWidgets('typing and clearing keep the welcome title stationary at $size', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = size;
      addTearDown(t.view.reset);
      final s = Scenario.find('chat.new')!.create();
      addTearDown(s.dispose);
      await t.pumpWidget(
        LocaleScope(
          notifier: LocaleController.preview(const Locale('en')),
          child: UnumApp(session: s),
        ),
      );
      await t.pumpAndSettle();
      final composer = find.byType(TRChatComposer);
      final l = t.element(composer).l10n;
      final title = find.text(l.chatHowCanIHelp, findRichText: true);
      final initial = t.getRect(title);
      expect(find.byType(TRActionGroup), findsNothing);
      for (final text in ['H', '']) {
        await t.enterText(find.descendant(of: composer, matching: find.byType(EditableText)), text);
        await t.pumpAndSettle();
        expect(t.getRect(title), initial);
        expect(find.byType(TRActionGroup), findsNothing);
      }
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('project names the scope without starter buttons', (t) async {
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
    expect(find.byType(TRActionGroup), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
