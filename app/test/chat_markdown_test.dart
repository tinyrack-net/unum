import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Ahem's full-width digits make even "1." wrap in the marker column.
  setUpAll(() async {
    final loader = FontLoader('packages/tinyrack_ui/PretendardJPVariable')
      ..addFont(rootBundle.load('packages/tinyrack_ui/assets/fonts/PretendardJPVariable.ttf'));
    await loader.load();
  });

  testWidgets('selectable code keeps the hand cursor across the expand action', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: const Scaffold(
          body: SelectionArea(child: CodeBlock(text: 'first\nsecond\nthird', maxLines: 1)),
        ),
      ),
    );
    final mouse = TestGesture(
      dispatcher: tester.sendEventToBinding,
      device: 42,
      kind: PointerDeviceKind.mouse,
    );
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    final label = tester.getRect(find.text('2 more lines'));
    for (final point in [
      label.centerLeft - const Offset(2, 0),
      label.center,
      label.centerRight + const Offset(2, 0),
    ]) {
      await mouse.moveTo(point);
      await tester.pumpAndSettle();
      expect(RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(42), SystemMouseCursors.click);
    }
    final block = tester.getRect(find.byType(TRCodeBlock));
    final viewport = tester.getRect(
      find.descendant(of: find.byType(TRCodeBlock), matching: find.byType(SingleChildScrollView)),
    );
    final copy = tester.getRect(
      find.descendant(of: find.byType(CopyIconButton), matching: find.byType(Icon)),
    );
    expect(label.left, closeTo(viewport.left, .01));
    expect(block.right - copy.right, closeTo(viewport.left - block.left, .01));
    await mouse.down(label.center);
    await mouse.up();
    await tester.pumpAndSettle();
    expect(find.text('third'), findsOneWidget);
    final header = find.byType(TRPaneHeader).last;
    final frame = tester.getRect(header);
    final icons = find.descendant(of: header, matching: find.byType(Icon));
    expect(icons, findsNWidgets(2));
    expect(
      tester.getRect(icons.first).left - frame.left,
      closeTo(frame.right - tester.getRect(icons.last).right, .01),
    );
  });

  for (final ordered in [false, true]) {
    testWidgets('${ordered ? 'ordered' : 'bullet'} chat list keeps paragraph gaps only between blocks', (
      tester,
    ) async {
      final first = ordered ? '1.' : '-';
      final second = ordered ? '2.' : '-';
      String? tapped;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: ChatMarkdown(
              '본문\n\n도입\n\n$first **하나**\n$second [둘](doc)\n'
              '    - 안쪽\n    - 다음\n\n마침',
              transcript: true,
              onRelativeLink: (link) => tapped = link,
            ),
          ),
        ),
      );
      Finder text(String value) => find.text(value, findRichText: true);
      Rect box(String value) => tester.getRect(text(value));
      double gap(String a, String b) => box(b).top - box(a).bottom;
      expect(gap('본문', '도입'), TRChatTypography.blockSpacing);
      expect(gap('도입', '하나'), TRChatTypography.blockSpacing);
      expect(gap('다음', '마침'), TRChatTypography.blockSpacing);
      expect(box('안쪽').left, greaterThan(box('둘').left));
      expect(gap('둘', '안쪽'), TRChatTypography.blockSpacing);
      expect(gap('하나', '둘'), 0);
      expect(gap('안쪽', '다음'), 0);
      await tester.tap(text('둘'));
      expect(tapped, 'doc');
    });
  }

  testWidgets('paragraphs inside a list item keep their block spacing', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: const Scaffold(body: ChatMarkdown('- 시작\n\n  계속\n\n- 끝', transcript: true)),
      ),
    );
    Rect box(String value) => tester.getRect(find.text(value, findRichText: true));
    expect(box('계속').top - box('시작').bottom, TRChatTypography.blockSpacing);
    expect(box('끝').top, box('계속').bottom);
  });
}
