import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/schedules_page.dart';

Future<void> _open(WidgetTester t, {ScheduleJson limits = const {}}) async {
  await t.binding.setSurfaceSize(const Size(900, 2400));
  addTearDown(() => t.binding.setSurfaceSize(null));
  final session = Scenario.find('settings.scheduled-tasks.edit')!.create();
  addTearDown(session.dispose);
  final row = session.backend.fixtures.tasks.first;
  final task = ScheduledTask.fromJson(row);
  row['definition'] = {
    ...task.definition,
    'trigger': {...task.trigger, ...limits},
  };
  await t.pumpWidget(
    MaterialApp(
      localizationsDelegates: appDelegates,
      theme: TinyrackTheme.light(),
      home: Scaffold(
        body: SchedulesPage(session: session, id: task.id, editor: ScheduleEditor.edit),
      ),
    ),
  );
  await t.pumpAndSettle();
}

Finder _field(String label) => find.byWidgetPredicate((w) => w is TRTextField && w.label == label);

Future<void> _toggle(WidgetTester t) async {
  await t.tap(find.text('When to stop'));
  await t.pumpAndSettle();
}

Future<void> _frequency(WidgetTester t, String frequency) async {
  final select = find.byWidgetPredicate((w) => w is TRSelect<String> && w.label == 'Frequency');
  t.widget<TRSelect<String>>(select).onValueChange!(frequency);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('weekly selection exposes state and requires a day before preview or save', (t) async {
    await _open(
      t,
      limits: {
        'frequency': 'weekly',
        'weekdays': [1],
      },
    );
    final mon = find.text('Mon');
    expect(t.getSemantics(mon), isSemantics(isSelected: true));
    await t.tap(mon);
    await t.pumpAndSettle();
    expect(t.getSemantics(mon), isSemantics(isSelected: false));
    expect(find.text(currentMessages.errorWeekdays), findsOneWidget);
    TRNavigationRow preview() => t.widget(find.widgetWithText(TRNavigationRow, 'Preview schedule'));
    expect(preview().disclosure, isFalse);
    expect(preview().onPressed, isNull);
    await t.tap(find.text('Tue'));
    await t.pumpAndSettle();
    expect(preview().onPressed, isNotNull);
    expect(find.text(currentMessages.errorWeekdays), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('empty limits start collapsed and summarize edits in either order', (t) async {
    await _open(t);
    expect(find.text('No end date or run limit'), findsOneWidget);
    expect(_field('End date'), findsNothing);
    expect(_field('Occurrences'), findsNothing);
    expect(_field('Time zone'), findsOneWidget);
    expect(t.widget<TRTextarea>(find.byType(TRTextarea)).label, currentMessages.skillsInstructions);
    await _toggle(t);
    await t.enterText(_field('Occurrences'), '5');
    await t.pump();
    expect(find.text('Run limit: 5'), findsOneWidget);
    await t.enterText(_field('End date'), '2030-12-01');
    await t.pump();
    expect(find.text('Until 2030-12-01 · Run limit: 5'), findsOneWidget);
    await t.enterText(_field('Occurrences'), '');
    await t.pump();
    expect(find.text('Until 2030-12-01'), findsOneWidget);
    await t.enterText(_field('End date'), ' ');
    await t.pump();
    expect(find.text('No end date or run limit'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('saved limit opens; collapse and frequency changes preserve invalid drafts', (t) async {
    await _open(t, limits: {'count': 3});
    expect(find.text('Run limit: 3'), findsOneWidget);
    await t.enterText(_field('End date'), '2030-');
    await t.enterText(_field('Occurrences'), 'oops');
    await t.pump();
    await _toggle(t);
    expect(find.text('Until 2030- · Run limit: oops'), findsOneWidget);
    expect(_field('Occurrences'), findsNothing);
    await t.tap(find.text('Preview schedule'));
    await t.pumpAndSettle();
    expect(find.textContaining('Occurrences must be a number'), findsOneWidget);
    expect(_field('Occurrences'), findsOneWidget);
    await _frequency(t, 'once');
    expect(find.text('When to stop'), findsNothing);
    await _frequency(t, 'daily');
    expect(find.text('Until 2030- · Run limit: oops'), findsOneWidget);
    expect(t.widget<TRTextField>(_field('End date')).controller!.text, '2030-');
    expect(t.widget<TRTextField>(_field('Occurrences')).controller!.text, 'oops');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
