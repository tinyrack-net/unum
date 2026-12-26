import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/fixtures.dart';

import 'support/chat_navigation.dart';

void main() {
  final work = find.byWidgetPredicate((w) => w is TRChatToolDisclosure && w.label == 'Work');
  final rows = find.byType(TRChatToolDisclosure);
  Finder prose(String text) => find.textContaining(text, findRichText: true);

  Future<NavigationSocket> mount(WidgetTester t, List<TranscriptItem> items, {bool running = false}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(items, running: running);
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 80));
    }
    return socket;
  }

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 80));
    }
  }

  testWidgets('tools, subagents and tools of a finished reply share one line', (t) async {
    await mount(t, [const UserItem('Go'), ...workBatch(running: false), const AssistantItem('Final answer')]);
    expect(rows, findsOneWidget);
    final row = t.widget<TRChatToolDisclosure>(work);
    expect(row.secondaryLabel, '· 8 actions');
    expect(row.issueLabel, '2 failed');
    expect(prose('Final answer'), findsOneWidget);
    expect(prose('check the release notes'), findsNothing);

    await t.tap(work);
    await settle(t);
    expect(prose('check the release notes'), findsOneWidget);
    double y(String label) => t.getCenter(find.textContaining(label)).dy;
    expect(y('Subagents') - y('3 actions'), 32);
    expect(y('2 actions') - y('Subagents'), 32);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a live reply folds when it ends at the tail', (t) async {
    final socket = await mount(t, [const UserItem('Go'), ...workBatch(running: false)], running: true);
    expect(work, findsNothing);
    socket.frames.add(const AssistantDelta('Final answer'));
    await settle(t);
    expect(work, findsNothing);
    socket.frames.add(const TurnDone());
    await settle(t);
    expect(work, findsOneWidget);
    expect(prose('Final answer'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a background report continues below the folded line', (t) async {
    final socket = await mount(t, [
      const UserItem('Go'),
      ...workBatch(running: false),
      const AssistantItem('Waiting for the subagents'),
    ]);
    expect(work, findsOneWidget);
    socket.frames.add(const ToolCallEvent('later', 'read', {'path': 'b.md'}));
    await settle(t);
    expect(work, findsOneWidget);
    expect(prose('check the release notes'), findsNothing);
    expect(prose('Waiting for the subagents'), findsOneWidget);
    socket.frames.add(const ToolResultEvent('later', true, 'ok'));
    socket.frames.add(const AssistantDelta('Final answer'));
    socket.frames.add(const TurnDone());
    await settle(t);
    expect(work, findsOneWidget);
    expect(t.widget<TRChatToolDisclosure>(work).secondaryLabel, '· 9 actions');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('an open step or a detached reader keeps the reply unfolded', (t) async {
    final socket = await mount(t, [const UserItem('Go'), ...workBatch(running: false)], running: true);
    await t.tap(find.textContaining('3 actions'));
    await settle(t);
    socket.frames.add(const AssistantDelta('Final answer'));
    socket.frames.add(const TurnDone());
    await settle(t);
    expect(work, findsNothing);
    expect(rows, findsWidgets);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a new snapshot keeps the steps open', (t) async {
    final items = [const UserItem('Go'), ...workBatch(running: false), const AssistantItem('Final answer')];
    final socket = await mount(t, items);
    await t.tap(work);
    await settle(t);
    socket.frames.add(Opened('demo', items, running: false, revision: 2));
    await settle(t);
    expect(t.widget<TRChatToolDisclosure>(work).open, isTrue);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('one group, a missing answer and long prose stay readable', (t) async {
    await mount(t, [const UserItem('Go'), ...toolBatch, const AssistantItem('Final answer')]);
    expect(work, findsNothing);
    expect(rows, findsOneWidget);
    await t.pumpWidget(const SizedBox());

    await mount(t, [const UserItem('Go'), ...workBatch(running: false)]);
    expect(work, findsNothing);
    await t.pumpWidget(const SizedBox());

    await mount(t, [
      const UserItem('Go'),
      ...workBatch(running: false),
      AssistantItem('Interim report. ${'Details ' * 90}'),
      const ToolItem('x', 'read', {'path': 'a.md'}, ok: true, output: 'ok'),
      const AssistantItem('Final answer'),
    ]);
    expect(work, findsOneWidget);
    expect(prose('Interim report'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a long turn folds once across the layout seam', (t) async {
    await mount(t, [
      for (var i = 0; i < 6; i++) ...[UserItem('Question $i'), AssistantItem('Answer $i')],
      const UserItem('Go'),
      for (var i = 0; i < 20; i++) ...[
        AssistantItem('Step $i'),
        ToolItem('t$i', 'read', const {}, ok: true, output: 'ok'),
      ],
      const AssistantItem('Final answer'),
    ]);
    expect(work, findsOneWidget);
    expect(t.widget<TRChatToolDisclosure>(work).secondaryLabel, '· 20 actions');
    expect(t.widget<ChatPage>(find.byType(ChatPage)).session.groupTools.value, isTrue);
    await t.pumpWidget(const SizedBox());
  });
}
