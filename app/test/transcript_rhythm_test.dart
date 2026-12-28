import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';

import 'support/chat_navigation.dart';

ToolItem _tool(String id) => ToolItem(id, 'example', const {}, ok: true, output: 'ok');

void main() {
  Future<void> show(WidgetTester t, List<TranscriptItem> items, {double width = 390}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = Size(width, 1000);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(items, running: false);
    for (var i = 0; i < 12; i++) {
      await t.pump(const Duration(milliseconds: 80));
    }
  }

  for (final width in [390.0, 1280.0]) {
    testWidgets('answers, steps and errors keep one rhythm at $width', (t) async {
      await show(t, [
        const UserItem('Go'),
        _tool('a'),
        _tool('b'),
        const RequestItem('q', ChoiceRequest(question: 'Ship it?', options: ['Yes', 'No']), RequestChosen(0)),
        _tool('c'),
        _tool('d'),
        _tool('e'),
        const ErrorItem('Stopped'),
      ], width: width);
      Rect at(String s) => t.getRect(find.textContaining(s));
      final first = at('Tool calls: 2'), answer = at('Ship it?'), second = at('Tool calls: 3');
      expect(answer.left, first.left);
      expect(answer.center.dy - first.center.dy, closeTo(32, 0.5));
      expect(second.center.dy - answer.center.dy, closeTo(32, 0.5));
      final alert = t.getRect(find.byType(TRAlert));
      final row = t.getRect(find.widgetWithText(TRChatToolDisclosure, 'Tool calls: 3'));
      expect(alert.top - row.bottom, 8);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('a long run of steps stays one row across the layout origin', (t) async {
    await show(t, [
      const UserItem('Earlier'),
      const AssistantItem('Done'),
      const UserItem('Go'),
      const AssistantItem('Checking'),
      for (var i = 0; i < 40; i++) _tool('t$i'),
      const ErrorItem('Stopped'),
    ]);
    expect(find.byType(TRChatToolDisclosure), findsOneWidget);
    expect(find.text('Tool calls: 40'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the transcript shows through to the bottom of the pane', (t) async {
    await show(t, [
      for (var i = 0; i < 30; i++) ...[UserItem('Question $i'), AssistantItem('Answer $i')],
    ]);
    final fade = find.byKey(const ValueKey('dock-fade'));
    final composer = t.getRect(find.byType(TRChatComposer));
    expect(t.getRect(fade).bottom, greaterThan(composer.bottom));
    expect(t.getRect(fade).top, lessThan(composer.top));
    final gradient = (t.widget<DecoratedBox>(fade).decoration as BoxDecoration).gradient! as LinearGradient;
    final alphas = gradient.colors.map((c) => c.a).toList();
    expect(alphas.first, 0);
    expect(alphas.last, 1);
    expect(alphas.sublist(1, alphas.length - 1).every((a) => a > 0 && a < 1), isTrue);
    await t.pumpWidget(const SizedBox());
  });
}
