import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/subagent_list.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';

SubagentRun run(String id, String status, {int? duration}) => SubagentRun.fromJson({
  'id': id,
  'batch': 'batch',
  'model': 'model',
  'status': status,
  'steps': 0,
  'started_at': 100,
  'finished_at': duration == null ? null : 100 + duration,
  'activity': [],
  'task': {'agent': 'agent', 'title': id, 'task': 'task'},
});

void main() {
  for (final width in [300.0, 720.0]) {
    testWidgets('stable task and column bounds at $width', (tester) async {
      const first = 'Z: a long title that must never grow the row when the status changes';
      const second = 'A';
      SubagentRun? selected;
      var stops = 0;
      Future<void> show(List<SubagentRun> runs) => tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: width < 400 ? TinyrackTheme.dark() : TinyrackTheme.light(),
          home: Center(
            child: SizedBox(
              width: width,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SubagentList(runs: runs, onSelect: (value) => selected = value, onStopAll: () => stops++),
                  const Text("next message"),
                ],
              ),
            ),
          ),
        ),
      );

      List<Rect> geometry() => [
        tester.getRect(find.text("next message")),
        tester.getRect(find.byType(SubagentList)),
        tester.getRect(find.byType(TRIconButton)),
        for (final row in [
          find.byKey(const ValueKey(first)),
          if (find.byKey(const ValueKey(second)).evaluate().isNotEmpty) find.byKey(const ValueKey(second)),
        ]) ...[
          tester.getRect(row),
          for (final text in find.descendant(of: row, matching: find.byType(TRText)).evaluate())
            tester.getRect(find.byWidget(text.widget)),
        ],
      ];

      final queued = run(first, 'queued');
      await show([queued]);
      expect(find.text('Subagents · 0/1'), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('Queued')), findsOneWidget);
      expect(find.byType(TRSettingsGroup), findsOneWidget);
      final single = geometry();
      expect(single, hasLength(6));
      await tester.tap(find.byType(TRIconButton));
      expect(stops, 1);
      await tester.tap(find.text(first));
      expect(selected, same(queued));
      await show([run(first, 'completed', duration: 65)]);
      expect(find.text('01:05'), findsOneWidget);
      expect(geometry(), single);
      expect(find.byType(TRIconButton).hitTestable(), findsNothing);

      final running = run(second, 'running');
      await show([queued, running]);
      expect(find.byType(TRSpinner), findsOneWidget);
      expect(find.text('Subagents · 0/2'), findsOneWidget);
      expect(tester.getTopLeft(find.text(first)).dy, lessThan(tester.getTopLeft(find.text(second)).dy));
      final multiple = geometry();
      expect(multiple, hasLength(9));
      await tester.tap(find.text(second));
      expect(selected, same(running));
      await show([run(first, 'waiting_for_approval'), run(second, 'completed', duration: 6000)]);
      expect(find.bySemanticsLabel(RegExp('Waiting for approval')), findsOneWidget);
      expect(find.text('100:00'), findsOneWidget);
      expect(geometry(), multiple);
      await tester.pump(const Duration(seconds: 1));
      expect(geometry(), multiple);
      await show([run(first, 'failed', duration: 9), run(second, 'cancelled', duration: 10)]);
      expect(find.bySemanticsLabel(RegExp('Failed')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('Cancelled')), findsOneWidget);
      expect(geometry(), multiple);
      expect(find.byType(TRIconButton).hitTestable(), findsNothing);
    });
  }
}
