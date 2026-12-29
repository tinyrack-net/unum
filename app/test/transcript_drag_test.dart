import 'package:flutter/rendering.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

import 'capture_fonts.dart';

Future<void> _mount(WidgetTester t, double width, List<TranscriptItem> items) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = Size(width, 360);
  addTearDown(t.view.reset);
  final session = DemoSession('chat.new', Routes.conversation('demo'), AppStage.ready);
  addTearDown(session.dispose);
  session.groupTools.value = true;
  await t.pumpWidget(
    MaterialApp(
      theme: TinyrackTheme.light(),
      localizationsDelegates: appDelegates,
      home: Scaffold(
        body: ReadOnlyTranscript(session: session, items: items),
      ),
    ),
  );
  await t.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  for (final reverse in [false, true]) {
    testWidgets('copy across three messages, reverse: $reverse', (t) async {
      await _mount(t, 640, const [
        UserItem('How do I check the current branch?'),
        AssistantItem('Run `git status` in the project directory.'),
        UserItem('And the last commit?'),
        AssistantItem('Use `git log -1` for the latest commit.'),
      ]);
      Offset point(String word, int pos) {
        final p = t.renderObject<RenderParagraph>(
          find.byWidgetPredicate((w) => w is RichText && w.text.toPlainText().contains(word)).first,
        );
        return p.localToGlobal(
          p.getOffsetForCaret(TextPosition(offset: pos), Rect.zero) + const Offset(0, 9),
        );
      }

      final start = point('Run', 0) + const Offset(1, 0);
      final end = point('latest', 29);
      final mouse = await t.startGesture(reverse ? end : start, kind: PointerDeviceKind.mouse);
      await mouse.moveTo(reverse ? start : end);
      await mouse.up();
      await t.pumpAndSettle();
      String? copied;
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (c) async {
        if (c.method == 'Clipboard.setData') copied = c.arguments['text'] as String;
        return null;
      });
      await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyC);
      await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await t.pump();
      expect(
        copied,
        'Run git status in the project directory.\n\nAnd the last commit?\n\nUse git log -1 for the latest',
      );
    });
  }
}
