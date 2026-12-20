import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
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
    final buffer = ReplyFrameBuffer(writes.add);
    void add(String s) => buffer.add(s, length: 1024, reading: false);
    add('안');
    add('녕');
    expect(writes, isEmpty);
    await tester.pump();
    expect(writes, ['안녕']);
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
    final buffer = ReplyFrameBuffer(writes.add);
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
}
