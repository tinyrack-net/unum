import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/transcript_extent.dart';
import 'package:unum_app/src/chat/frame_buffer.dart';
import 'package:unum_app/src/chat/transcript_scroll.dart';

void main() {
  Widget list(TranscriptController controller, double height) => Directionality(
    textDirection: TextDirection.ltr,
    child: ListView(
      controller: controller,
      children: [SizedBox(height: height)],
    ),
  );

  testWidgets('a stalled send frame cannot consume the entire glide', (t) async {
    final scroll = TranscriptController(follow: () => true, live: () => false);
    addTearDown(scroll.dispose);
    await t.pumpWidget(list(scroll, 1200));
    scroll.moveToTail(sent: true);
    await t.pumpWidget(list(scroll, 1600));
    await t.pump(const Duration(milliseconds: 16));
    await t.pump(const Duration(milliseconds: 500));
    expect(scroll.offset, inInclusiveRange(700, 900));
    await t.pumpAndSettle(const Duration(milliseconds: 16));
    expect(scroll.offset, 1000);
    expect(scroll.position.isScrollingNotifier.value, isFalse);
  });

  testWidgets('turn retargets the prompt, then hands new overflow to live following', (t) async {
    final scroll = TranscriptController(follow: () => true, live: () => true);
    addTearDown(scroll.dispose);
    await t.pumpWidget(list(scroll, 1200));
    scroll.page = (row: TranscriptExtent(600), available: 600);
    scroll.moveToTail(sent: true);
    await t.pumpWidget(list(scroll, 1600));
    expect(scroll.offset, 600);
    await t.pump(TRMotion.normal);
    expect(scroll.offset, inExclusiveRange(600, 1000));
    // A newly measured row adds 40 pixels before the prompt and the reply
    // grows 250 pixels beyond the page while the animation is in progress.
    scroll.page!.row.height = 850;
    await t.pumpWidget(list(scroll, 1890));
    await t.pump(TRMotion.normal);
    expect(scroll.offset, closeTo(1040, 0.5));
    await t.pumpAndSettle(const Duration(milliseconds: 16));
    expect(scroll.offset, 1290);
  });

  testWidgets('scrolling interrupts a long turn and reduced motion skips it', (t) async {
    var follow = true;
    final scroll = TranscriptController(follow: () => follow, live: () => false);
    addTearDown(scroll.dispose);
    await t.pumpWidget(list(scroll, 1200));
    scroll.moveToTail(sent: true);
    await t.pumpWidget(list(scroll, 3200));
    await t.pump(TRMotion.normal);
    expect(scroll.offset, inExclusiveRange(600, 2600));
    scroll.position.pointerScroll(-80);
    follow = false;
    final reading = scroll.offset;
    await t.pumpAndSettle();
    expect(scroll.offset, reading);
    scroll.reduceMotion = true;
    follow = true;
    scroll.moveToTail(sent: true);
    await t.pumpWidget(list(scroll, 3400));
    expect(scroll.offset, 2800);
    expect(scroll.position.isScrollingNotifier.value, isFalse);
  });

  for (final hz in [60, 90, 120, 144]) {
    testWidgets('$hz Hz: growing reply glides, retargets and stops at the exact tail', (tester) async {
      final scroll = TranscriptController(follow: () => true, live: () => true);
      addTearDown(scroll.dispose);
      final frame = Duration(microseconds: (1000000 / hz).round());
      await tester.pumpWidget(list(scroll, 1200));
      expect(scroll.offset, 600);
      await tester.pumpWidget(list(scroll, 1227));
      expect(scroll.offset, 600);
      for (var i = 0; i < 4; i++) {
        final before = scroll.offset;
        await tester.pump(frame);
        expect(scroll.offset - before, inExclusiveRange(0, 5));
      }
      final before = scroll.offset;
      await tester.pumpWidget(list(scroll, 1254));
      expect(scroll.offset, closeTo(before, .001));
      await tester.pumpAndSettle(frame);
      expect(scroll.offset, 654);
      expect(scroll.position.isScrollingNotifier.value, isFalse);
    });
  }

  testWidgets('wheel and selection take priority; motion preference and history snap', (tester) async {
    var follow = true;
    var live = false;
    final scroll = TranscriptController(follow: () => follow, live: () => live);
    addTearDown(scroll.dispose);
    await tester.pumpWidget(list(scroll, 1200));
    await tester.pumpWidget(list(scroll, 1250));
    expect(scroll.offset, 650);
    live = true;
    scroll.reduceMotion = true;
    await tester.pumpWidget(list(scroll, 1300));
    expect(scroll.offset, 700);
    scroll.reduceMotion = false;
    await tester.pumpWidget(list(scroll, 1327));
    await tester.pump(const Duration(milliseconds: 16));
    follow = false;
    final reading = scroll.offset;
    await tester.pumpAndSettle();
    expect(scroll.offset, reading);
    follow = true;
    await tester.pumpWidget(list(scroll, 1354));
    await tester.pump(const Duration(milliseconds: 16));
    scroll.position.pointerScroll(-80);
    follow = false;
    final user = scroll.offset;
    await tester.pumpWidget(list(scroll, 1400));
    await tester.pumpAndSettle();
    expect(scroll.offset, user);
    expect(user, lessThan(reading));
  });

  testWidgets('bursts coalesce; terminal events flush once; disposal drops queued work', (tester) async {
    final writes = <String>[];
    final buffer = ReplyFrameBuffer(writes.add, sincePaint: tester.binding.clock.stopwatch());
    void add(String s) => buffer.add(s, length: 1024, reading: false);
    add('안');
    add('녕');
    expect(writes, isEmpty);
    await tester.pump();
    expect(writes, ['안녕']);
    // Host time must not count toward the pacing interval under a fake clock.
    sleep(const Duration(milliseconds: 40));
    add('👩‍');
    await tester.pump(const Duration(milliseconds: 8));
    add('💻');
    buffer.flush();
    expect(writes, ['안녕', '👩‍💻']);
    add('discard');
    buffer.dispose();
    await tester.pumpAndSettle();
    expect(writes, ['안녕', '👩‍💻']);
  });
  testWidgets('reading history does not schedule empty frames or delay a final flush', (tester) async {
    final writes = <String>[];
    final buffer = ReplyFrameBuffer(writes.add, sincePaint: tester.binding.clock.stopwatch());
    buffer.add('first', length: 20000, reading: true);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await tester.pump(const Duration(milliseconds: 65));
    expect(writes, ['first']);
    buffer.add('last', length: 20000, reading: true);
    buffer.flush();
    await tester.pump(const Duration(milliseconds: 80));
    expect(writes, ['first', 'last']);
    buffer.dispose();
  });
  testWidgets('reading scroll defers queued frames until quiet or return to tail', (t) async {
    final writes = <String>[];
    final buffer = ReplyFrameBuffer(writes.add, sincePaint: t.binding.clock.stopwatch());
    addTearDown(buffer.dispose);
    buffer.add('one', length: 12000, reading: false);
    buffer.readingScroll();
    await t.pump(const Duration(milliseconds: 120));
    buffer.add('two', length: 12003, reading: true);
    buffer.readingScroll();
    await t.pump(const Duration(milliseconds: 120));
    expect(writes, isEmpty);
    await t.pump(const Duration(milliseconds: 61));
    expect(writes, ['onetwo']);
    buffer.readingScroll();
    buffer.add('three', length: 12006, reading: true);
    buffer.resumeFollowing();
    expect(writes, ['onetwo', 'three']);
  });

  testWidgets('continuous scrolling bounds latency and never delays terminal events', (t) async {
    final writes = <String>[];
    final buffer = ReplyFrameBuffer(writes.add, sincePaint: t.binding.clock.stopwatch());
    for (var i = 0; i < 10; i++) {
      buffer.readingScroll();
      buffer.add('$i', length: 8192, reading: true);
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(writes, ['0123456789']);
    buffer.add('end', length: 8202, reading: true);
    buffer.flush();
    expect(writes.last, 'end');
    buffer.add('discard', length: 8205, reading: true);
    buffer.dispose();
    await t.pump(const Duration(seconds: 2));
    expect(writes, ['0123456789', 'end']);
  });
  testWidgets('very long replies pace frames without delaying a terminal flush', (tester) async {
    final writes = <String>[];
    final buffer = ReplyFrameBuffer(writes.add, sincePaint: tester.binding.clock.stopwatch());
    addTearDown(buffer.dispose);
    void add(String s) => buffer.add(s, length: 100000, reading: false);
    add('first');
    await tester.pump();
    add('a');
    await tester.pump(const Duration(milliseconds: 80));
    expect(writes, ['first']);
    add('b');
    await tester.pump(const Duration(milliseconds: 81));
    expect(writes, ['first', 'ab']);
    add('last');
    buffer.flush();
    expect(writes, ['first', 'ab', 'last']);
    await tester.pump(const Duration(milliseconds: 200));
    expect(writes, hasLength(3));
  });
}
