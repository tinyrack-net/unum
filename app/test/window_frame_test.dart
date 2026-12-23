import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/device/window_frame.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:window_manager/window_manager.dart' as wm;

void main() {
  testWidgets('Mobile keeps the whole viewport', (tester) async {
    await tester.pumpWidget(const DesktopFrame(child: SizedBox.expand()));
    expect(find.byType(UnumTitleBar), findsNothing);
    expect(tester.getSize(find.byType(SizedBox)), tester.getSize(find.byType(DesktopFrame)));
  });

  for (final dark in [false, true]) {
    testWidgets('Window actions and restore state (dark: $dark)', (tester) async {
      final actions = <String>[];
      Future<void> render(bool maximized) => tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: dark ? TinyrackTheme.dark() : TinyrackTheme.light(),
          home: Column(
            children: [
              UnumTitleBar(
                maximized: maximized,
                onMinimize: () => actions.add('minimize'),
                onToggle: () => actions.add('toggle'),
                onClose: () => actions.add('close'),
              ),
            ],
          ),
        ),
      );
      await render(false);
      expect(find.bySemanticsLabel('Unum'), findsOneWidget);
      final bar = tester.getRect(find.byType(UnumTitleBar));
      final snap = tester.getRect(find.byType(wm.MaximizeButtonArea));
      final controls = find.byType(TRWindowControl);
      expect(controls, findsNWidgets(3));
      expect(snap, tester.getRect(controls.at(1)));
      expect(snap.left, tester.getRect(controls.first).right);
      expect(snap.right, tester.getRect(controls.last).left);
      expect(tester.getRect(controls.last).right, bar.right);
      expect(tester.getRect(find.byType(wm.DragToMoveArea)).right, tester.getRect(controls.first).left);
      await tester.tap(find.text('Window'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Minimize'));
      await tester.pumpAndSettle();
      expect(actions.removeLast(), 'minimize');
      await tester.tap(find.bySemanticsLabel('Minimize'));
      await tester.tap(find.bySemanticsLabel('Maximize'));
      await render(true);
      await tester.tap(find.bySemanticsLabel('Restore'));
      await tester.tap(find.bySemanticsLabel('Close'));
      expect(actions, ['minimize', 'toggle', 'toggle', 'close']);
    });
  }
}
