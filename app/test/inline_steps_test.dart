import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

SubagentItem _agent(String id) => SubagentItem(
  SubagentRun.fromJson({
    'id': id,
    'batch': 'batch-$id',
    'status': 'completed',
    'model': 'demo',
    'steps': 1,
    'activity': [],
    'started_at': 1,
    'finished_at': 2,
    'task': {'agent': 'review', 'title': 'Review $id', 'task': 'Check changes'},
    'response': 'Result $id',
    'result': 'Result $id',
  }),
);

Future<void> _mount(WidgetTester t, double width, List<TranscriptItem> items) async {
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = Size(width, 1100);
  addTearDown(t.view.reset);
  final session = DemoSession('chat.new', Routes.conversation('demo'), AppStage.ready);
  addTearDown(session.dispose);
  session.groupTools.value = true;
  await t.pumpWidget(
    MaterialApp(
      theme: TinyrackTheme.light(),
      localizationsDelegates: appDelegates,
      home: Scaffold(
        body: ReadOnlyTranscript(session: session, items: items),
      ),
    ),
  );
  await t.pumpAndSettle();
}

Finder get _groups => find.textContaining('Subagents');
Finder _detail(String text) => find.textContaining(text, findRichText: true);
Finder _inline(String text) => find.descendant(of: find.byType(ReadOnlyTranscript), matching: _detail(text));
Future<void> _tap(WidgetTester t, Finder row) async {
  await t.tap(row);
  await t.pumpAndSettle();
}

void main() {
  for (final width in [390.0, 1024.0]) {
    testWidgets('file step shows selection before raw arguments at $width', (t) async {
      await _mount(t, width, const [
        UserItem('Read', attachments: [ChatAttachment('doc', 'theme.css', 'text/css', 100, null, null)]),
        ToolItem(
          'read',
          'file_read',
          {
            'id': 'doc',
            'text': {'start_line': 42},
          },
          ok: true,
          output: '42: .button {}',
        ),
      ]);
      await _tap(t, find.byType(TRChatToolDisclosure));
      expect(_detail('42: .button {}'), findsOneWidget);
      expect(_detail('start_line'), findsNothing);
      await _tap(t, find.text('Raw data'));
      expect(_detail('start_line'), findsOneWidget);
    });
  }
  testWidgets('HTML preview reports dimensions but never recreates a screenshot', (t) async {
    await _mount(t, 1024, const [
      ToolItem(
        'preview',
        'file_preview',
        {'id': 'doc'},
        ok: true,
        output: '{"id":"doc","width":390,"height":844,"layout":{}}',
      ),
    ]);
    await _tap(t, find.byType(TRChatToolDisclosure));
    expect(_detail('390 × 844 px'), findsOneWidget);
    expect(_detail('The preview screenshot was not saved.'), findsOneWidget);
  });
  for (final width in [767.0, 768.0]) {
    for (final (name, label, detail) in [
      ('grouped thought', 'Thought process', 'First reasoning'),
      ('grouped agent', 'Review one', 'Result one'),
      ('standalone agent', 'Review solo', 'Result solo'),
    ]) {
      final panel = width < 768 || name.contains('agent');
      testWidgets('$name at $width uses ${panel ? "a panel" : "inline details"}', (t) async {
        final grouped = name != 'standalone agent';
        await _mount(
          t,
          width,
          grouped ? [const SummaryItem('shared', 'First reasoning'), _agent('one')] : [_agent('solo')],
        );
        if (grouped) await _tap(t, _groups);
        expect(_detail(detail), findsNothing);
        final row = find.text(label);
        await _tap(t, row);
        expect(_detail(detail), findsOneWidget);
        if (panel) {
          expect(_inline(detail), findsNothing);
          await t.binding.handlePopRoute();
          await t.pumpAndSettle();
        } else {
          expect(_inline(detail), findsOneWidget);
          await _tap(t, row);
        }
        expect(_detail(detail), findsNothing);
        expect(row.hitTestable(), findsOneWidget);
      });
    }
  }

  testWidgets('thoughts with repeated ids expand independently across groups', (t) async {
    await _mount(t, 1024, [
      const SummaryItem('shared', 'First reasoning'),
      _agent('one'),
      const AssistantItem('Between groups'),
      const SummaryItem('shared', 'Second reasoning'),
      _agent('two'),
    ]);
    await _tap(t, _groups.first);
    await _tap(t, _groups.last);
    final thoughts = find.text('Thought process');
    expect(thoughts, findsNWidgets(2));
    await _tap(t, thoughts.last);
    expect(_inline('Second reasoning'), findsOneWidget);
    expect(_detail('First reasoning'), findsNothing);
    await _tap(t, thoughts.first);
    expect(_inline('First reasoning'), findsOneWidget);
    expect(_inline('Second reasoning'), findsOneWidget);
    await _tap(t, thoughts.last);
    expect(_inline('First reasoning'), findsOneWidget);
    expect(_detail('Second reasoning'), findsNothing);
  });
}
