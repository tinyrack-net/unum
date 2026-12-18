import 'package:agent_app/src/l10n/localization.dart';
import 'package:agent_app/src/device/window_frame.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

void main() {
  testWidgets('Mobile keeps the whole viewport', (tester) async {
    await tester.pumpWidget(const DesktopFrame(child: SizedBox.expand()));
    expect(find.byType(AgentTitleBar), findsNothing);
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
              AgentTitleBar(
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
      expect(find.text('AGENT'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Minimize'));
      await tester.tap(find.bySemanticsLabel('Maximize'));
      await render(true);
      await tester.tap(find.bySemanticsLabel('Restore'));
      await tester.tap(find.bySemanticsLabel('Close'));
      expect(actions, ['minimize', 'toggle', 'toggle', 'close']);
    });
  }
}
