import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/queue_panel.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/density_preferences.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity;

Future<void> _mount(WidgetTester tester, DensityMode mode, double width, Widget body) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, 900);
  addTearDown(tester.view.reset);
  final preferences = DensityPreferences(null)..value = mode;
  addTearDown(preferences.dispose);
  await tester.pumpWidget(
    DensityPreferencesScope(
      notifier: preferences,
      child: MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light().copyWith(platform: TargetPlatform.iOS),
        builder: (_, child) => AppDensity(child: child!),
        home: Scaffold(body: body),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final mode in [DensityMode.standard, DensityMode.comfortable]) {
    testWidgets('tablet queue commands stay visible and tappable without hover ($mode)', (tester) async {
      final changes = <QueueChange>[];
      await _mount(
        tester,
        mode,
        820,
        Align(
          alignment: Alignment.bottomCenter,
          child: QueuePanel(
            queue: const QueueChanged(1, false, [QueuedMessage('a', 'First'), QueuedMessage('b', 'Second')]),
            running: true,
            onChange: changes.add,
          ),
        ),
      );
      final pill = find.byKey(const ValueKey('queue-pill'));
      expect(tester.getSize(pill).height, mode == DensityMode.standard ? 32 : 48);
      await tester.tap(pill);
      await tester.pumpAndSettle();
      expect(find.byType(TRDrawer), findsNothing);
      final row = find.descendant(of: find.byType(TRPopover), matching: find.byKey(const ValueKey('a')));
      final navigation = find.descendant(of: row, matching: find.byType(TRNavigationRow));
      expect(tester.widget<TRNavigationRow>(navigation).revealActions, isFalse);
      final delete = find.descendant(
        of: row,
        matching: find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Delete 1'),
      );
      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(changes.single.action, QueueAction.remove);
      expect(changes.single.id, 'a');
    });

    for (final width in [390.0, 620.0]) {
      testWidgets('tool surface retains navigation ($mode at $width)', (tester) async {
        final session = AppSession.demo()..groupTools.value = false;
        addTearDown(session.dispose);
        await _mount(
          tester,
          mode,
          width,
          ReadOnlyTranscript(
            session: session,
            items: const [
              UserItem('Start'),
              ToolItem('a', 'read', {}, ok: true, output: 'First'),
              ToolItem('b', 'write', {}, ok: true, output: 'Second'),
              AssistantItem('Done'),
            ],
          ),
        );
        await tester.tap(find.byType(TRChatToolDisclosure).first);
        await tester.pumpAndSettle();
        expect(find.byType(TRDrawer), width == 390 ? findsOneWidget : findsNothing);
        expect(find.byType(TRDialog), width == 390 ? findsNothing : findsOneWidget);
        await tester.tap(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Next'));
        await tester.pumpAndSettle();
        expect(tester.widget<TRCodeBlock>(find.byType(TRCodeBlock)).code, 'Second');
      });
    }
  }
}
