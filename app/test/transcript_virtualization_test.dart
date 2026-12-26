import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/transcript_scroll.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

import 'support/chat_navigation.dart';

TranscriptController _controller(WidgetTester t) => t
    .widgetList<Scrollable>(find.byType(Scrollable))
    .map((w) => w.controller)
    .whereType<TranscriptController>()
    .single;

void main() {
  testWidgets('one long live page recycles rows without losing its prompt or a detached reader', (t) async {
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(const [UserItem('older'), AssistantItem('old reply')]);
    await t.pumpAndSettle();
    t.widget<TRChatComposer>(find.byType(TRChatComposer)).onSend('new question');
    Future<void> advance() async {
      for (var i = 0; i < 12; i++) {
        await t.pump(const Duration(milliseconds: 80));
      }
    }

    await advance();
    final scroll = _controller(t);
    expect(scroll.mode, TranscriptScrollMode.anchored);
    expect(scroll.pageSpace, greaterThan(0));
    final top = t.getTopLeft(find.text('new question')).dy;
    socket.frames.add(const ThoughtEvent(1));
    await advance();
    expect(t.getTopLeft(find.text('new question')).dy, closeTo(top, 1));
    for (var i = 2; i <= 96; i++) {
      socket.frames.add(ThoughtEvent(i));
    }
    await advance();
    expect(scroll.mode, TranscriptScrollMode.following);
    expect(scroll.atTail, isTrue);
    expect(scroll.pageSpace, 0);
    expect(find.text('new question', skipOffstage: false), findsNothing);
    expect(find.byType(TRChatStatusRow, skipOffstage: false).evaluate().length, inExclusiveRange(1, 60));
    scroll.position.pointerScroll(-350);
    await t.pump();
    final reading = scroll.offset;
    socket.frames.add(const ThoughtEvent(97));
    await advance();
    expect(scroll.mode, TranscriptScrollMode.detached);
    expect(scroll.offset, closeTo(reading, 1));
    scroll.position.pointerScroll(10000);
    await advance();
    expect(scroll.atTail, isTrue);
    expect(scroll.mode, TranscriptScrollMode.following);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('reasoning opens on tap, streams while open and absorbs its duration', (t) async {
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(const [UserItem('question')], running: true);
    await t.pump();
    socket.frames.add(const SummaryDelta('s', 'first'));
    await t.pump();
    await t.pump();
    final row = find.widgetWithText(TRChatToolDisclosure, 'Thought process');
    expect(row, findsOneWidget);
    expect(t.widget<TRChatToolDisclosure>(row).open, isFalse);
    await t.tap(find.text('Thought process'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(t.widget<TRChatToolDisclosure>(row).open, isTrue);
    socket.frames.add(const SummaryDelta('s', ' second ![x](https://example.test/x.png)'));
    await t.pump();
    await t.pump();
    expect(t.widget<ChatMarkdown>(find.byType(ChatMarkdown)).data, startsWith('first second'));
    expect(find.byType(Image), findsNothing);
    socket.frames.add(const ThoughtEvent(5));
    await t.pump();
    await t.pump();
    expect(find.text('Thought process · 5s'), findsOneWidget);
    expect(find.text('Thinking · 5s'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('live reasoning is the only progress row and settles in place', (t) async {
    final (socket, _) = await mountChatNavigation(t);
    socket.snapshot(const [UserItem('question')], running: true);
    await t.pump();
    final now = DateTime.now();
    Future<void> add(CoreEvent event) async {
      socket.frames.add(event);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
    }

    TRChatToolDisclosure row() => t.widget(find.byType(TRChatToolDisclosure));
    await add(TurnActivity(TurnPhase.reasoning, null, now, now));
    expect(find.byType(TRChatStatusRow), findsOneWidget);
    await add(const SummaryDelta('s', 'first'));
    expect(find.byType(TRChatStatusRow), findsNothing);
    expect((row().label, row().status), ('Thinking', TRChatToolStatus.running));
    final top = t.getTopLeft(find.byType(TRChatToolDisclosure));
    await t.tap(find.byType(TRChatToolDisclosure));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await add(const ThoughtEvent(5));
    await add(TurnActivity(TurnPhase.generating, 'env_exec', now, now));
    expect(
      (row().label, row().status, row().open),
      ('Thought process · 5s', TRChatToolStatus.succeeded, true),
    );
    expect(t.getTopLeft(find.byType(TRChatToolDisclosure)), top);
    expect(find.byType(TRChatStatusRow), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a clipped answer is copyable only after its prompt is loaded', (t) async {
    final session = DemoSession('chat.new', Routes.conversation('demo'), AppStage.ready);
    addTearDown(session.dispose);
    final previous = Completer<TranscriptPage>();
    await t.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.light(),
        localizationsDelegates: appDelegates,
        home: Scaffold(
          body: ReadOnlyTranscript(
            session: session,
            items: const [AssistantItem('suffix'), UserItem('next'), AssistantItem('full')],
            itemStart: 2,
            turnStart: 1,
            older: (before) {
              expect(before, 2);
              return previous.future;
            },
          ),
        ),
      ),
    );
    await t.pump();
    Iterable<String> copies() => t.widgetList<CopyIconButton>(find.byType(CopyIconButton)).map((b) => b.text);
    expect(copies(), unorderedEquals(['next', 'full']));
    previous.complete(const TranscriptPage([UserItem('prompt'), AssistantItem('prefix')]));
    await t.pumpAndSettle();
    expect(copies(), unorderedEquals(['prompt', 'prefix\n\nsuffix', 'next', 'full']));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a hidden origin splits a collapsed group and bounded prefetch leaves a manual control', (
    t,
  ) async {
    final (socket, _) = await mountChatNavigation(t);
    final session = t.widget<ChatPage>(find.byType(ChatPage)).session;
    session.groupTools.value = true;
    socket.frames.add(
      Opened(
        socket.current,
        [
          for (var i = 0; i < 128; i++)
            if (i == 104) const AssistantItem(' ') else ToolItem('id$i', 'example', const {}, ok: true),
        ],
        running: false,
        itemStart: 10,
        turnStart: 1,
        requestId: socket.request,
        revision: 1,
      ),
    );
    await t.pumpAndSettle();
    expect(find.byType(TRChatToolDisclosure), findsNWidgets(2));
    expect(find.text('Load more').hitTestable(), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
