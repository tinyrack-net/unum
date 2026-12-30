import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/schedules_page.dart';

import 'package:unum_app/src/settings_framework.dart';

Future<void> _open(
  WidgetTester t, {
  ScheduleJson limits = const {},
  ScheduleEditor editor = ScheduleEditor.edit,
}) async {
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
        body: SchedulesPage(
          session: session,
          id: editor == ScheduleEditor.create ? null : task.id,
          editor: editor,
        ),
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

bool _canSave(WidgetTester t) =>
    (t.widget<SettingsPage>(find.byType(SettingsPage)).pattern as Editing).save != null;
bool _canPreview(WidgetTester t) =>
    t.widget<TRNavigationRow>(find.widgetWithText(TRNavigationRow, 'Preview schedule')).onPressed != null;
Future<void> _type(WidgetTester t, Finder target, String text) async {
  await t.enterText(target, text);
  await t.pumpAndSettle();
}

void main() {
  testWidgets('create needs name and active action; preview only needs the trigger', (t) async {
    await _open(t, editor: ScheduleEditor.create);
    final l = currentMessages;
    await _type(t, _field(l.commonName), 'Task');
    expect(_canSave(t), isFalse);
    expect(_canPreview(t), isTrue);
    expect(t.widget<TRTextarea>(find.byType(TRTextarea)).errorText, isNotNull);
    await _type(t, find.byType(TRTextarea), 'Run');
    expect(_canSave(t), isTrue);
    final action = find.byWidgetPredicate((w) => w is TRSelect<String> && w.label == l.scheduleAction);
    t.widget<TRSelect<String>>(action).onValueChange!('reminder');
    await t.pumpAndSettle();
    expect(_canSave(t), isFalse);
    await _type(t, find.byType(TRTextarea), 'Remember');
    expect(_canSave(t), isTrue);
    t.widget<TRSelect<String>>(action).onValueChange!('capsule');
    await t.pumpAndSettle();
    expect(_canSave(t), isFalse);
    for (final invalid in ['[1]', '{']) {
      await _type(t, _field(l.scheduleArguments), invalid);
      expect(find.text(l.errorCapsuleScope), findsOneWidget);
    }
    await _type(t, _field(l.scheduleArguments), '{}');
    expect(find.text(l.errorCapsuleScope), findsNothing);
    expect(_canSave(t), isFalse);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('duplicate is immediately creatable but still validates edits', (t) async {
    await _open(t, editor: ScheduleEditor.duplicate);
    expect(_canSave(t), isTrue);
    final l = currentMessages;
    await _type(t, _field(l.commonName), ' ');
    expect(_canSave(t), isFalse);
    await _type(t, _field(l.commonName), 'Copy');
    await _frequency(t, 'interval');
    for (final (label, invalid, valid) in [
      (l.scheduleMinutes, '4', '5'),
      (l.scheduleStartDate, '2030-02-29', '2032-02-29'),
      (l.scheduleTime, '24:01', '23:59'),
      (l.scheduleTimeZone, ' ', 'UTC'),
    ]) {
      await _type(t, _field(label), invalid);
      expect(_canSave(t), isFalse);
      expect(_canPreview(t), isFalse);
      expect(t.widget<TRTextField>(_field(label)).errorText, isNotNull);
      await _type(t, _field(label), valid);
      expect(_canSave(t), isTrue);
      expect(_canPreview(t), isTrue);
    }
    await t.tap(find.text(l.scheduleAdvanced));
    await t.pumpAndSettle();
    for (final (label, invalid) in [(l.scheduleTimeout, '61'), (l.scheduleGrace, '-1')]) {
      await _type(t, _field(label), invalid);
      expect(_canSave(t), isFalse);
      expect(_canPreview(t), isTrue);
      await _type(t, _field(label), '0');
      expect(_canSave(t), isTrue);
    }
    await t.pumpWidget(const SizedBox.shrink());
  });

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
    expect(find.textContaining('Occurrences must be a number'), findsOneWidget);
    expect(_canPreview(t), isFalse);
    expect(_canSave(t), isFalse);
    await _toggle(t);
    expect(_field('Occurrences'), findsNothing);
    expect(_canPreview(t), isFalse);
    await _frequency(t, 'once');
    expect(find.text('When to stop'), findsNothing);
    expect(_canSave(t), isTrue);
    await _frequency(t, 'daily');
    expect(_canSave(t), isFalse);
    await _toggle(t);
    expect(t.widget<TRTextField>(_field('End date')).controller!.text, '2030-');
    expect(t.widget<TRTextField>(_field('Occurrences')).controller!.text, 'oops');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
