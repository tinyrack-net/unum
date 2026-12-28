import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/action_facts.dart';
import 'package:unum_app/src/core_client.dart';

import 'support/chat_navigation.dart';

void main() {
  const turn = [
    UserItem('Check release readiness'),
    AssistantItem('Checking tests and workspace.'),
    ToolItem('a', 'env_exec', {'cmd': 'git status -sb'}, ok: true, output: '## main'),
    ToolItem('b', 'env_exec', {'cmd': 'flutter test'}, ok: true, output: 'All tests passed!'),
    AssistantItem('Checking development guidelines.'),
    ToolItem('c', 'skill_read', {'name': 'unum-development'}, ok: true, output: 'Development guidelines'),
    AssistantItem('Ready for release.'),
  ];
  final rows = find.byType(TRChatToolDisclosure);
  final details = find.byType(ActionDetails);
  Finder prose(String text) => find.textContaining(text, findRichText: true);

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 80));
    }
  }

  Future<NavigationSocket> mount(
    WidgetTester t,
    List<TranscriptItem> items, {
    bool running = false,
    bool mobile = false,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 900);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(items, running: running);
    await settle(t);
    return socket;
  }

  testWidgets('finished turns keep prose, a group and a standalone tool in reading order', (t) async {
    await mount(t, turn, mobile: true);
    expect(rows, findsNWidgets(2));
    expect(t.widget<TRChatToolDisclosure>(rows.first).label, 'Tool calls: 2');
    expect(t.widget<TRChatToolDisclosure>(rows.first).open, isFalse);
    expect(t.widget<TRChatToolDisclosure>(rows.last).label, 'Read skill');
    final order = [
      prose('Checking tests'),
      rows.first,
      prose('Checking development'),
      rows.last,
      prose('Ready for release'),
    ];
    for (var i = 1; i < order.length; i++) {
      expect(t.getCenter(order[i]).dy, greaterThan(t.getCenter(order[i - 1]).dy));
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('live calls, failures and turn completion never open a group or tool automatically', (t) async {
    final socket = await mount(t, [turn.first], running: true);
    Future<void> receive(CoreEvent event, int count) async {
      socket.frames.add(event);
      await settle(t);
      expect(rows, findsNWidgets(count));
      expect(t.widgetList<TRChatToolDisclosure>(rows).map((row) => row.open), everyElement(isFalse));
      expect(details, findsNothing);
    }

    await receive(const ToolCallEvent('a', 'env_exec', {'cmd': 'git status -sb'}), 1);
    await receive(const ToolResultEvent('a', true, '## main'), 1);
    await receive(const ToolCallEvent('b', 'env_exec', {'cmd': 'flutter test'}), 1);
    await receive(const ToolResultEvent('b', false, 'Test failed'), 1);
    await receive(const AssistantDelta('Checking guidelines.'), 1);
    await receive(const ToolCallEvent('c', 'skill_read', {'name': 'unum-development'}), 2);
    await receive(const ToolResultEvent('c', true, 'Development guidelines'), 2);
    await receive(const AssistantDelta('Final answer'), 2);
    await receive(const TurnDone(), 2);
    expect(prose('Checking guidelines.'), findsOneWidget);
    expect(prose('Final answer'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('desktop toggles grouped and standalone output directly inside the tapped row', (t) async {
    await mount(t, turn);
    Future<void> toggle(Finder row) async {
      await t.tapAt(t.getTopLeft(row) + const Offset(16, 16));
      await settle(t);
    }

    expect(prose('Development guidelines'), findsNothing);
    await toggle(rows.first);
    expect(rows, findsNWidgets(4));
    expect(details, findsNothing);
    final command = rows.at(2);
    expect(t.widget<TRChatToolDisclosure>(command).subject, 'flutter test');
    final arrow = find.descendant(of: command, matching: find.byType(AnimatedRotation));
    expect(t.widget<AnimatedRotation>(arrow).turns, 0);
    expect(find.descendant(of: command, matching: find.text('Run command flutter test')), findsOneWidget);
    await toggle(command);
    expect(t.widget<AnimatedRotation>(arrow).turns, 0.25);
    expect(find.descendant(of: command, matching: prose('All tests passed!').hitTestable()), findsOneWidget);
    await toggle(command);
    expect(t.widget<TRChatToolDisclosure>(command).open, isFalse);
    expect(t.widget<TRChatToolDisclosure>(rows.first).open, isTrue);
    await toggle(rows.first);
    expect(rows, findsNWidgets(2));
    await toggle(rows.last);
    expect(find.descendant(of: rows.last, matching: prose('Development guidelines')), findsOneWidget);
    await toggle(rows.last);
    expect(t.widget<TRChatToolDisclosure>(rows.last).open, isFalse);
    await t.pumpWidget(const SizedBox());
  });
}
