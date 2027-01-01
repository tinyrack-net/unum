import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/transcript_scroll.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/fixtures.dart';

import 'support/chat_navigation.dart';

/// Disclosures in earlier turns grow downward from a fixed header, whatever
/// the live turn does meanwhile. Every frame is checked, not just the end.
class _Harness {
  _Harness(this.t, this.socket);
  final WidgetTester t;
  final NavigationSocket socket;
  int _n = 0;

  static Future<_Harness> mount(
    WidgetTester t, {
    double width = 1280,
    bool running = true,
    List<TranscriptItem>? target,
    List<TranscriptItem> recent = const [],
    List<TranscriptItem> live = const [AssistantItem('Live reply')],
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = Size(width, 844);
    addTearDown(t.view.reset);
    final (socket, _) = await mountChatNavigation(t);
    t.widget<ChatPage>(find.byType(ChatPage)).session.groupTools.value = true;
    socket.snapshot([
      for (var i = 0; i < 16; i++) ...[
        UserItem('Question $i'),
        if (i == 7) ...target ?? tools('a', 6),
        if (i == 9) ...tools('b', 4),
        if (i == 15) ...recent,
        AssistantItem('Answer $i'),
      ],
      const UserItem('Live question'),
      ...live,
    ], running: running);
    final h = _Harness(t, socket);
    await h.idle(12, 80);
    return h;
  }

  static List<TranscriptItem> tools(String id, int count) => [
    for (var n = 0; n < count; n++) ToolItem('$id$n', 'example', const {}, ok: true, output: 'ok $n'),
  ];

  TranscriptController get scroll => t
      .widgetList<Scrollable>(find.byType(Scrollable))
      .map((w) => w.controller)
      .whereType<TranscriptController>()
      .single;

  Finder group(int count) =>
      find.byWidgetPredicate((w) => w is TRChatToolDisclosure && w.label == 'Tool calls: $count');
  double y(Finder f) => t.getTopLeft(f).dy;

  Future<void> idle(int frames, [int ms = 16]) async {
    for (var i = 0; i < frames; i++) {
      await t.pump(Duration(milliseconds: ms));
    }
  }

  Future<void> place(Finder f, [double at = 260]) async {
    for (var i = 0; i < 80 && f.evaluate().isEmpty; i++) {
      scroll.position.pointerScroll(-80);
      await t.pump();
    }
    scroll.position.pointerScroll(y(f) - at);
    await idle(20);
    expect(y(f), closeTo(at, 1));
    expect(scroll.offset, lessThan(0), reason: 'the row must precede the center');
  }

  Future<void> tap(Finder f) => t.tapAt(t.getTopLeft(f) + const Offset(40, 14));

  /// Returns the largest distance of the header from [top] over all frames.
  Future<double> watch(
    Finder f, {
    required double top,
    int frames = 40,
    int ms = 16,
    void Function(int)? each,
  }) async {
    var worst = 0.0;
    for (var i = 0; i < frames; i++) {
      each?.call(i);
      await t.pump(Duration(milliseconds: ms));
      final error = (y(f) - top).abs();
      if (error > worst) worst = error;
    }
    return worst;
  }

  void delta(int i) => socket.frames.add(AssistantDelta('\n\nStreamed paragraph ${_n++}.'));
  Future<void> done() => t.pumpWidget(const SizedBox());
}

void main() {
  testWidgets('dragging a collapsed tool header never selects preceding transcript text', (t) async {
    final h = await _Harness.mount(t, running: false);
    final group = h.group(6);
    await h.place(group);
    final drag = await t.startGesture(t.getCenter(group), kind: PointerDeviceKind.mouse);
    await t.pump(const Duration(milliseconds: 320));
    await drag.moveBy(const Offset(-100, -65));
    await t.pump();
    await drag.moveBy(const Offset(-180, -85));
    await drag.up();
    await h.idle(12);
    expect(t.widget<TRChatToolDisclosure>(group).open, isFalse);
    expect(t.renderObjectList<RenderParagraph>(find.byType(RichText)).expand((p) => p.selections), isEmpty);
    await h.tap(group);
    await h.idle(20);
    expect(t.widget<TRChatToolDisclosure>(group).open, isTrue);
  });
  for (final width in [390.0, 1280.0]) {
    for (final ms in [8, 16, 100]) {
      testWidgets('opens and closes in place while a reply streams ($width, $ms ms)', (t) async {
        final h = await _Harness.mount(t, width: width);
        final f = h.group(6);
        await h.place(f);
        final closed = t.getSize(f).height;
        for (final open in [true, false, true]) {
          await h.tap(f);
          expect(await h.watch(f, top: 260, ms: ms, frames: 60, each: h.delta), lessThan(1));
          expect(t.getSize(f).height, open ? greaterThan(closed + 50) : closeTo(closed, 1));
        }
        expect(h.scroll.mode, TranscriptScrollMode.detached);
        await h.done();
      });
    }
  }

  testWidgets('reversing the toggle mid-animation never moves the header', (t) async {
    final h = await _Harness.mount(t);
    final f = h.group(6);
    await h.place(f);
    for (final frames in [3, 5, 2, 7, 4, 40]) {
      await h.tap(f);
      expect(await h.watch(f, top: 260, frames: frames, each: h.delta), lessThan(1));
    }
    await h.done();
  });

  testWidgets('tools, a new reply and the end of the turn arrive during the animation', (t) async {
    final h = await _Harness.mount(t);
    final f = h.group(6);
    await h.place(f);
    await h.tap(f);
    final worst = await h.watch(
      f,
      top: 260,
      each: (i) => switch (i) {
        2 => h.socket.frames.add(const ToolCallEvent('n1', 'example', {})),
        4 => h.socket.frames.add(const ToolResultEvent('n1', true, 'ok')),
        5 => h.socket.frames.add(const AssistantStart()),
        6 || 7 => h.delta(i),
        8 => h.socket.frames.add(const TurnDone()),
        _ => null,
      },
    );
    expect(worst, lessThan(1));
    await h.done();
  });

  testWidgets('scrolling during the animation moves the header by exactly that amount', (t) async {
    final h = await _Harness.mount(t);
    final f = h.group(6);
    await h.place(f);
    await h.tap(f);
    expect(await h.watch(f, top: 260, frames: 4, each: h.delta), lessThan(1));
    h.scroll.position.pointerScroll(-50);
    expect(await h.watch(f, top: 310, each: h.delta), lessThan(1));
    await h.done();
  });

  testWidgets('a touch drag during the animation keeps tracking the finger', (t) async {
    final h = await _Harness.mount(t, width: 390);
    final f = h.group(6);
    await h.place(f);
    await h.tap(f);
    await h.idle(2);
    final drag = await t.startGesture(const Offset(200, 500));
    await drag.moveBy(const Offset(0, 30));
    await t.pump(const Duration(milliseconds: 16));
    var last = h.y(f);
    for (var i = 0; i < 20; i++) {
      h.delta(i);
      await drag.moveBy(const Offset(0, 4));
      await t.pump(const Duration(milliseconds: 16));
      expect(h.y(f) - last, closeTo(4, 1), reason: 'frame $i');
      last = h.y(f);
    }
    await drag.up();
    await h.done();
  });

  testWidgets('two groups toggled together keep the upper header fixed', (t) async {
    final h = await _Harness.mount(t);
    final upper = h.group(6), lower = h.group(4);
    await h.place(upper);
    await h.tap(upper);
    expect(await h.watch(upper, top: 260, frames: 3, each: h.delta), lessThan(1));
    await h.tap(lower);
    expect(await h.watch(upper, top: 260, each: h.delta), lessThan(1));
    await h.done();
  });

  testWidgets('one call inside an open group expands inline below a fixed header', (t) async {
    final h = await _Harness.mount(t);
    final f = h.group(6);
    await h.place(f);
    await h.tap(f);
    await h.watch(f, top: 260);
    final call = find.descendant(of: f, matching: find.byType(TRChatToolDisclosure)).at(2);
    final top = h.y(call), height = t.getSize(f).height;
    await h.tap(call);
    expect(await h.watch(call, top: top, each: h.delta), lessThan(1));
    expect(find.descendant(of: call, matching: find.text('ok 2')), findsOneWidget);
    expect(find.byType(TRDialog), findsNothing);
    expect(t.getSize(f).height, greaterThan(height));
    await h.tap(call);
    expect(await h.watch(call, top: top, each: h.delta), lessThan(1));
    expect(t.getSize(f).height, height);
    await h.done();
  });

  testWidgets('thoughts and subagents share a line that expands in place', (t) async {
    final h = await _Harness.mount(
      t,
      target: [SummaryItem('s', 'Considered options. ' * 60), ...agentBatch()],
    );
    final f = find.byWidgetPredicate((w) => w is TRChatToolDisclosure && w.label.startsWith('Subagents'));
    await h.place(f);
    final height = t.getSize(f).height;
    await h.tap(f);
    expect(await h.watch(f, top: 260, each: h.delta), lessThan(1));
    expect(t.getSize(f).height, greaterThan(height + 100));
    for (final step in ['Thought process', 'Docs', 'Web', 'Mobile']) {
      expect(find.descendant(of: f, matching: find.text(step)), findsOneWidget);
    }
    await h.tap(f);
    expect(await h.watch(f, top: 260, each: h.delta), lessThan(1));
    expect(t.getSize(f).height, closeTo(height, 1));
    await h.done();
  });

  testWidgets('reduced motion opens in one step without a jump', (t) async {
    final h = await _Harness.mount(t);
    final f = h.group(6);
    await h.place(f);
    t.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
      disableAnimations: true,
    );
    addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await h.idle(5);
    for (var i = 0; i < 4; i++) {
      await h.tap(f);
      expect(await h.watch(f, top: 260, frames: 10, each: h.delta), lessThan(1));
    }
    await h.done();
  });

  testWidgets('a group in the live turn stays put while its reply grows', (t) async {
    final h = await _Harness.mount(t, live: [..._Harness.tools('c', 5), const AssistantItem('Live reply')]);
    final f = h.group(5);
    final top = h.y(f);
    for (var i = 0; i < 2; i++) {
      await h.tap(f);
      expect(await h.watch(f, top: top, frames: 30, each: i == 0 ? h.delta : null), lessThan(1));
    }
    await h.done();
  });

  testWidgets('resizing the window mid-animation leaves no pending correction', (t) async {
    final h = await _Harness.mount(t);
    final f = h.group(6);
    await h.place(f);
    await h.tap(f);
    await h.idle(3);
    t.view.physicalSize = const Size(900, 844);
    await h.idle(30);
    final top = h.y(f);
    expect(await h.watch(f, top: top, each: h.delta), lessThan(1));
    await h.tap(f);
    expect(await h.watch(f, top: top, each: h.delta), lessThan(1));
    await h.done();
  });

  testWidgets('returning to the tail after toggling follows the stream again', (t) async {
    final h = await _Harness.mount(t);
    final f = h.group(6);
    await h.place(f);
    await h.tap(f);
    await h.watch(f, top: 260, each: h.delta);
    h.scroll.position.pointerScroll(100000);
    await h.idle(5);
    for (var i = 0; i < 10; i++) {
      h.delta(i);
      await h.idle(3);
    }
    await h.idle(40);
    expect(h.scroll.mode, TranscriptScrollMode.following);
    expect(h.scroll.atTail, isTrue);
    await h.done();
  });

  testWidgets('a group visible at the tail opens in place and closing resumes following', (t) async {
    final h = await _Harness.mount(t, recent: _Harness.tools('z', 7));
    await t.widget<ChatPage>(find.byType(ChatPage)).session.setPageTurns(false);
    await h.idle(20, 80);
    final f = h.group(7);
    expect(h.scroll.atTail, isTrue);
    final top = h.y(f);
    await h.tap(f);
    expect(await h.watch(f, top: top, each: h.delta), lessThan(1));
    expect(h.scroll.mode, TranscriptScrollMode.detached);
    await h.tap(f);
    expect(await h.watch(f, top: top, each: h.delta), lessThan(1));
    h.scroll.position.pointerScroll(100000);
    await h.idle(60);
    expect(h.scroll.atTail, isTrue);
    await h.done();
  });

  testWidgets('a fling that starts during the animation never reverses', (t) async {
    final h = await _Harness.mount(t, width: 390);
    final f = h.group(6);
    await h.place(f);
    await h.tap(f);
    await h.idle(2);
    await t.flingFrom(const Offset(200, 500), const Offset(0, 60), 900);
    var last = h.y(f);
    for (var i = 0; i < 25; i++) {
      h.delta(i);
      await t.pump(const Duration(milliseconds: 16));
      if (f.evaluate().isEmpty) break;
      expect(h.y(f), greaterThanOrEqualTo(last - 1), reason: 'frame $i');
      last = h.y(f);
    }
    await h.done();
  });
}
