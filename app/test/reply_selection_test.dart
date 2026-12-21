import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  for (final scroll in [false, true]) {
    testWidgets('stream preserves selection at paint, scroll=$scroll', (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final boundary = GlobalKey();
      Future<List<int>> pixels() async {
        final box = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        // Inspect the layer already painted, not a repaint scheduled by
        // selection registration in the post-frame callbacks.
        final image = (box.debugLayer! as OffsetLayer).toImageSync(const Rect.fromLTWH(0, 0, 200, 24));
        final bytes = await tester.runAsync(() => image.toByteData());
        image.dispose();
        return bytes!.buffer.asUint8List();
      }

      final prefix = 'alpha bravo charlie delta ' * 19;
      Widget build(String text) => MaterialApp(
        theme: TinyrackTheme.light(),
        localizationsDelegates: appDelegates,
        home: Scaffold(
          body: ListView(
            controller: controller,
            children: [
              const SizedBox(height: 150),
              RepaintBoundary(
                key: boundary,
                child: SelectionArea(
                  child: StreamingReply(text: text, latest: true, streaming: true, complete: false),
                ),
              ),
              const SizedBox(height: 600),
            ],
          ),
        ),
      );
      await tester.pumpWidget(build(prefix));
      await tester.pumpAndSettle();
      RenderParagraph paragraph() => tester.renderObject(
        find.descendant(of: find.byType(StreamingReply), matching: find.byType(RichText)).first,
      );
      final origin = paragraph().localToGlobal(Offset(scroll ? 162 : 2, 10));
      final plain = await pixels();
      final mouse = await tester.startGesture(origin, kind: PointerDeviceKind.mouse);
      await mouse.moveTo(origin + Offset(scroll ? -160 : 160, 0));
      await mouse.up();
      await tester.pumpAndSettle();
      final selected = paragraph().selections.single;
      expect(selected.isCollapsed, isFalse);
      if (scroll) {
        controller.jumpTo(80);
        await tester.pumpAndSettle();
      }
      final highlighted = await pixels();
      expect(highlighted, isNot(equals(plain)));
      for (final tail in [
        'one',
        'one two',
        'one two three four five',
        'one two three four five\n\nNext paragraph',
      ]) {
        await tester.pumpWidget(build('$prefix$tail'));
        expect(await pixels(), equals(highlighted));
        await tester.pump(const Duration(milliseconds: 16));
        expect(paragraph().selections, [selected], reason: tail);
        expect(await pixels(), equals(highlighted));

        expect(find.textContaining(tail.split('\n\n').last, findRichText: true), findsOneWidget);
      }
    });
  }
}
