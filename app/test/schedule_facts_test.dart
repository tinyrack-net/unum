import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/action_facts.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  testWidgets('next run uses the scheduled zone across DST and falls back to UTC', (t) async {
    for (final (utc, zone, expected) in [
      ('2030-01-07T01:00:00Z', 'America/New_York', '2030-01-06 20:00 (America/New_York)'),
      ('2030-07-07T01:00:00Z', 'America/New_York', '2030-07-06 21:00 (America/New_York)'),
      ('2030-01-07T01:00:00Z', 'Unknown/Zone', '2030-01-07 01:00:00 UTC'),
    ]) {
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: ActionFacts(
              tool: 'schedule_create',
              arguments: {
                'next_run': utc,
                'task': {
                  'trigger': {'timezone': zone},
                },
              },
            ),
          ),
        ),
      );
      expect(find.text(expected, findRichText: true), findsOneWidget);
    }
  });

  testWidgets('only the approval header owns the task name, not the capsule name', (t) async {
    const arguments = {
      'task': {
        'name': 'Monthly report',
        'trigger': {
          'frequency': 'monthly',
          'last_day': true,
          'time': '12:30',
          'timezone': 'Asia/Tokyo',
          'date': '2030-01-01',
          'until': '2031-01-01',
          'count': 6,
        },
        'project_id': null,
        'notify': 'failure',
        'timeout_minutes': 0,
        'grace_minutes': 5,
        'action': {
          'type': 'capsule',
          'name': 'Reports',
          'tool': 'generate',
          'args': {
            'weekdays': [1, 2],
            'token': 'private',
          },
        },
      },
    };
    for (final history in [false, true]) {
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: ActionFacts(tool: 'schedule_update', arguments: arguments, history: history),
            ),
          ),
        ),
      );
      expect(
        find.textContaining('Monthly report', findRichText: true),
        history ? findsOneWidget : findsNothing,
      );
      expect(find.textContaining('private', findRichText: true), findsNothing);
      for (final text in [
        'Last day of each month · 12:30 (Asia/Tokyo)',
        '2030-01-01 · Until 2031-01-01 · Run limit: 6',
        'Scope: Global · Notify: Only on failure',
        'No time limit · Grace period (minutes): 5',
        'Reports',
        'weekdays 1',
        'weekdays 2',
        '••••••',
      ]) {
        expect(find.textContaining(text, findRichText: true), findsOneWidget);
      }
    }
  });
}
