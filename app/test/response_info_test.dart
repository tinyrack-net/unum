import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';

import 'support/chat_navigation.dart';

Finder _action(String label) => find.byWidgetPredicate((w) => w is TRIconButton && w.label == label);

void main() {
  final info = _action('Response info');
  for (final width in [390.0, 1280.0]) {
    testWidgets('response info beside copy opens and dismisses at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.reset);
      final (socket, _) = await mountChatNavigation(t);
      socket.snapshot([
        const UserItem('Question'),
        TranscriptItem.fromJson({
          'type': 'assistant',
          'text': 'Answer',
          'usage_calls': [
            {
              'model': 'model-a',
              'input': 100,
              'output': 20,
              'cache_read': 80,
              'cache_creation': 12,
              'reasoning': 7,
            },
            {
              'model': 'model-b',
              'input': 300,
              'output': 31,
              'cache_read': 20,
              'cache_creation': 0,
              'reasoning': 2,
            },
          ],
        }),
      ]);
      await t.pumpAndSettle();
      final copy = find.descendant(of: find.byType(TRChatResponse), matching: _action('Copy message'));
      final before = t.getRect(copy);
      expect(info, findsOneWidget);
      expect(t.getCenter(info).dy, before.center.dy);
      expect(t.getRect(info).left, greaterThanOrEqualTo(before.right));
      expect(find.text('Cache hit rate'), findsNothing);
      await t.tap(info);
      await t.pumpAndSettle();
      final panel = find.byType(width < 600 ? TRDrawer : TRPopover);
      expect(find.descendant(of: panel, matching: find.text('Cache hit rate')), findsOneWidget);
      for (final value in [
        'Model calls',
        '2',
        '25%',
        '400',
        '51',
        '451',
        '100',
        '12',
        '9',
        'model-a · model-b',
      ]) {
        expect(find.text(value), findsWidgets, reason: value);
      }
      await t.tapAt(const Offset(4, 4));
      await t.pumpAndSettle();
      expect(find.text('Cache hit rate'), findsNothing);
      expect(t.getRect(copy), before);
    });
  }

  testWidgets('each response opens with its own cumulative usage collapsed', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 2600);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot([
      for (var n = 1; n <= 10; n++) ...[
        UserItem('Question $n'),
        TranscriptItem.fromJson({
          'type': 'assistant',
          'text': 'Answer $n',
          'usage_calls': [
            {'model': 'model-$n', 'input': 80, 'output': 12, 'cache_read': 28},
          ],
          'usage_total': {
            'responses': n,
            'input': 80 * n,
            'output': 12 * n,
            'cache_read': 28 * n,
            'paired_input': 80 * n,
            'paired_read': 28 * n,
            'partial': false,
          },
        }),
      ],
    ]);
    await t.pumpAndSettle();
    expect(info, findsNWidgets(10));
    final actions = [for (var i = 0; i < 10; i++) t.getCenter(info.at(i))]
      ..sort((a, b) => a.dy.compareTo(b.dy));
    final disclosure = find.text('Conversation total');
    for (var n = 1; n <= 10; n++) {
      await t.tapAt(actions[n - 1]);
      await t.pumpAndSettle();
      expect(find.text('model-$n'), findsOneWidget);
      expect(find.text('92').hitTestable(), findsOneWidget);
      if (n == 1) {
        expect(disclosure, findsNothing);
      } else {
        expect(find.text('${92 * n} tokens').hitTestable(), findsOneWidget);
        expect(find.text('Responses').hitTestable(), findsNothing);
        final total = find.text('${92 * n}').hitTestable();
        expect(total, findsNothing);
        await t.tap(disclosure);
        await t.pumpAndSettle();
        expect(total, findsOneWidget);
        expect(find.text('${80 * n}').hitTestable(), findsOneWidget);
        expect(find.text('${12 * n}').hitTestable(), findsOneWidget);
        expect(find.text('Responses').hitTestable(), findsOneWidget);
        expect(find.text('$n').hitTestable(), findsOneWidget);
        expect(find.text('${28 * n}').hitTestable(), findsOneWidget);
        expect(find.text('35%').hitTestable(), findsNWidgets(2));
        if (n == 10) {
          await t.tap(disclosure);
          await t.pumpAndSettle();
          expect(total, findsNothing);
        }
      }
      await t.tapAt(const Offset(4, 4));
      await t.pumpAndSettle();
    }
  });

  testWidgets('a tail page uses the server total including unloaded responses', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 900);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    socket.frames.add(
      Opened(
        socket.current,
        [
          const UserItem('Question 10'),
          TranscriptItem.fromJson({
            'type': 'assistant',
            'text': 'Answer 10',
            'usage_calls': [
              {'model': 'latest', 'input': 80, 'output': 12, 'cache_read': 20},
            ],
            'usage_total': {
              'responses': 10,
              'input': 1200,
              'output': 180,
              'cache_read': 400,
              'cache_creation': 35,
              'reasoning': 75,
              'paired_input': 1000,
              'paired_read': 400,
              'partial': true,
            },
          }),
        ],
        running: false,
        itemStart: 18,
        turnStart: 9,
        requestId: socket.request,
        revision: 1,
      ),
    );
    await t.pumpAndSettle();
    await t.tap(info);
    await t.pumpAndSettle();
    expect(find.text('25%').hitTestable(), findsOneWidget);
    expect(find.text('1,380 tokens').hitTestable(), findsOneWidget);
    expect(find.text('1,380').hitTestable(), findsNothing);
    await t.tap(find.text('Conversation total'));
    await t.pumpAndSettle();
    for (final value in [
      '1,380',
      '1,200',
      '180',
      '400',
      '35',
      '75',
      '40%',
      'Each metric uses only calls that reported it.',
    ]) {
      expect(find.text(value).hitTestable(), findsOneWidget, reason: value);
    }
  });

  testWidgets('a reported cache miss does not turn unreported calls into misses', (t) async {
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(const [
      UserItem('Question'),
      AssistantItem(
        'Answer',
        usageCalls: [
          ResponseUsageCall(model: 'same', input: 80, cacheRead: 0),
          ResponseUsageCall(model: 'same', input: 20, cacheRead: 10),
          ResponseUsageCall(model: 'same', input: 100),
        ],
      ),
    ]);
    await t.pumpAndSettle();
    await t.tap(info);
    await t.pumpAndSettle();
    expect(find.text('10%'), findsOneWidget);
    expect(find.text('Each metric uses only calls that reported it.'), findsOneWidget);
    expect(find.text('same'), findsOneWidget);
  });

  testWidgets('previous and current response info show only their own usage', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 844);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(const [
      UserItem('Previous'),
      AssistantItem(
        'Earlier answer',
        usageCalls: [ResponseUsageCall(model: 'earlier-model', input: 75, output: 14, cacheRead: 0)],
      ),
      UserItem('Current'),
    ], running: true);
    await t.pump();
    socket.frames
      ..add(const AssistantStart())
      ..add(const AssistantDelta('Current answer'))
      ..add(
        const AssistantUsage(
          [ResponseUsageCall(model: 'current-model', input: 90, output: 23, cacheRead: 45)],
          usageTotal: ResponseUsageTotal(
            responses: 2,
            input: 165,
            output: 37,
            cacheRead: 45,
            pairedInput: 165,
            pairedRead: 45,
          ),
        ),
      )
      ..add(const TurnDone());
    await t.pumpAndSettle();
    expect(info, findsNWidgets(2));
    final firstIsEarlier = t.getCenter(info.first).dy < t.getCenter(info.last).dy;
    final earlier = firstIsEarlier ? info.first : info.last;
    final current = firstIsEarlier ? info.last : info.first;
    await t.tap(earlier);
    await t.pumpAndSettle();
    expect(find.text('earlier-model'), findsOneWidget);
    expect(find.text('89'), findsOneWidget);
    expect(find.text('0%'), findsOneWidget);
    expect(find.text('current-model'), findsNothing);
    expect(find.text('Conversation total'), findsNothing);
    await t.tapAt(const Offset(4, 4));
    await t.pumpAndSettle();
    await t.tap(current);
    await t.pumpAndSettle();
    expect(find.text('current-model'), findsOneWidget);
    expect(find.text('113'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
    expect(find.text('earlier-model'), findsNothing);
    expect(find.text('202 tokens').hitTestable(), findsOneWidget);
    await t.tap(find.text('Conversation total'));
    await t.pumpAndSettle();
    expect(find.text('27.3%').hitTestable(), findsOneWidget);
  });

  testWidgets('live usage stays with its completed answer and preserves missing counters', (t) async {
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(const [
      UserItem('Previous'),
      AssistantItem('Legacy answer'),
      UserItem('New'),
    ], running: true);
    await t.pump();
    socket.frames
      ..add(const AssistantStart())
      ..add(const AssistantDelta('New answer'))
      ..add(const AssistantUsage([ResponseUsageCall(model: 'live-model', input: 60, output: 0)]));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(info, findsNothing);
    socket.frames.add(const TurnDone());
    await t.pumpAndSettle();
    expect(info, findsOneWidget);
    await t.tap(info);
    await t.pumpAndSettle();
    expect(find.text('Model calls'), findsNothing);
    expect(find.text('live-model'), findsOneWidget);
    expect(find.text('0'), findsWidgets);
    expect(find.text('Not reported'), findsWidgets);
  });
}
