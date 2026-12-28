import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/window_frame.dart';

void main() {
  testWidgets('resize hint follows native edges and clears on exit or maximize', (tester) async {
    Future<void> show(bool enabled) => tester.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.light(),
        home: WindowResizeFrame(enabled: enabled, child: const SizedBox.expand()),
      ),
    );
    Border border() {
      final box = tester.widget<DecoratedBox>(
        find.descendant(of: find.byType(WindowResizeFrame), matching: find.byType(DecoratedBox)),
      );
      return (box.decoration as BoxDecoration).border! as Border;
    }

    await show(true);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(400, 200));
    addTearDown(mouse.removePointer);
    expect(border(), const Border());
    await mouse.moveTo(const Offset(1, 200));
    await tester.pump();
    expect(border().left.width, greaterThan(0));
    expect(border().top, BorderSide.none);
    await mouse.moveTo(const Offset(799, 599));
    await tester.pump();
    expect(border().left, BorderSide.none);
    expect(border().right.width, greaterThan(0));
    expect(border().bottom, border().right);
    await mouse.moveTo(const Offset(801, 600));
    await tester.pump();
    expect(border(), const Border());
    await mouse.moveTo(const Offset(300, 1));
    await tester.pump();
    expect(border().top.width, greaterThan(0));
    await show(false);
    expect(border(), const Border());
    await mouse.moveTo(const Offset(1, 1));
    await tester.pump();
    expect(border(), const Border());
  });
}
