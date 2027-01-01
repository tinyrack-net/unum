import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/rendering.dart' show OffsetLayer;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/transcript_scroll.dart';
import 'package:unum_app/src/core_client.dart' as wire;

import '../test/support/chat_navigation.dart';

Future<void> pageTurns(WidgetTester t) async {
  final binding = IntegrationTestWidgetsFlutterBinding.instance;
  final previous = binding.framePolicy;
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  addTearDown(() => binding.framePolicy = previous);
  final (socket, visit) = await mountChatNavigation(t, scenario: 'chat.history');
  final history = <wire.TranscriptItem>[
    for (var i = 0; i < 12; i++) ...[wire.UserItem('Question $i'), wire.AssistantItem('Answer $i')],
  ];
  final field = find.descendant(of: find.byType(TRChatComposer), matching: find.byType(EditableText));
  final viewport = find.byWidgetPredicate((w) => w is Scrollable && w.controller is TranscriptController);
  TranscriptController scroll() => t.widget<Scrollable>(viewport).controller! as TranscriptController;
  double y(String text) => t.getTopLeft(find.text(text)).dy;
  void expectAnchored(String text) {
    // Screen coordinates include the system status bar. Keep the original
    // content bound and verify the whole label clears the keyboard/composer.
    final top = t.view.viewPadding.top / t.view.devicePixelRatio;
    final label = t.getRect(find.text(text));
    expect(label.top - top, allOf(greaterThanOrEqualTo(0), lessThan(155)));
    expect(label.bottom, lessThanOrEqualTo(t.getTopLeft(field).dy));
  }

  Future<void> shot(String name) async {
    if (!Platform.isAndroid) {
      await t.pump(const Duration(milliseconds: 300));
      final view = binding.renderViews.single;
      final layer = view.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & view.size, pixelRatio: t.view.devicePixelRatio);
      final data = await image.toByteData(format: ImageByteFormat.png);
      image.dispose();
      final dir = Platform.environment['OUT'] ?? Platform.environment['UNUM_TEST_ROOT']!;
      await Directory(dir).create(recursive: true);
      await File('$dir/turn-$name.png').writeAsBytes(data!.buffer.asUint8List());
      return;
    }
    debugPrint('android turns: $name');
    await t.pump(const Duration(seconds: 2));
  }

  Future<void> send(String text, {bool fresh = false, bool fling = false}) async {
    if (Platform.isAndroid) {
      // On cold launch Flutter can paint before Android serves the view.
      for (var attempt = 0; attempt < 3; attempt++) {
        await t.tap(field);
        for (var i = 0; i < 20 && t.view.viewInsets.bottom == 0; i++) {
          await t.pump(const Duration(milliseconds: 100));
        }
        if (t.view.viewInsets.bottom > 0) break;
        t.widget<EditableText>(field).focusNode.unfocus();
        await t.pump();
      }
      expect(t.view.viewInsets.bottom, isPositive);
    } else {
      await t.tap(field);
    }
    t.widget<EditableText>(field).controller.text = text;
    await t.pump();
    await t.pump(TRMotion.slow);
    final button = find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Send');
    if (fling) {
      await t.fling(viewport, const Offset(0, 160), 2200);
      await t.pump();
      expect(scroll().position.isScrollingNotifier.value, isTrue);
    }
    final previous = fresh ? null : scroll();
    final start = previous?.position.pixels ?? 0;
    final samples = <int>[];
    void sample() => samples.add(previous!.position.pixels.round());
    previous?.addListener(sample);
    await t.tap(button);
    await t.pump();
    if (fresh) {
      socket.frames.add(
        wire.Created(
          wire.ConversationSummary.fromJson({
            'id': 'fresh',
            'title': 'Fresh chat',
            'created_at': 1,
            'updated_at': 1,
          }),
        ),
      );
    }
    socket.frames
      ..add(const wire.AssistantStart())
      ..add(const wire.AssistantDelta('A short reply.'))
      ..add(const wire.TurnDone());
    if (!fresh) history.addAll([wire.UserItem(text), const wire.AssistantItem('A short reply.')]);
    await t.pump(const Duration(seconds: 1));
    previous?.removeListener(sample);
    final c = scroll();
    if (fling) await shot('fling');
    debugPrint(
      '${Platform.operatingSystem} turns: $text $start -> $samples end=${c.position.maxScrollExtent} y=${find.text(text).evaluate().isEmpty ? "offscreen" : y(text)} ime=${t.view.viewInsets.bottom} mode=${c.mode} reduced=${c.reduceMotion}',
    );
    if (!fresh && !c.reduceMotion) {
      expect(samples.any((p) => p > start + 1 && p < c.position.maxScrollExtent - 1), isTrue);
    }
    expect(c.atTail, isTrue);
    expect(c.mode, TranscriptScrollMode.anchored);
    expectAnchored(text);
  }

  socket.snapshot(history);
  await t.pumpAndSettle();
  await shot('initial');
  await send('First follow-up');
  await shot('sent');
  await send('Second follow-up');
  await visit('other');
  socket.snapshot(const [wire.UserItem('Another session'), wire.AssistantItem('Welcome.')]);
  await t.pumpAndSettle();
  await shot('other');
  await visit('demo');
  socket.snapshot(history);
  await t.pumpAndSettle();
  await shot('returned');
  expectAnchored('Second follow-up');
  await t.drag(viewport, const Offset(0, 260));
  await t.pumpAndSettle();
  final reading = scroll().position.pixels;
  expect(scroll().mode, TranscriptScrollMode.detached);
  await visit('other');
  await visit('demo');
  socket.snapshot(history);
  await t.pumpAndSettle();
  debugPrint('${Platform.operatingSystem} turns: reading $reading -> ${scroll().position.pixels}');
  expect(scroll().position.pixels, closeTo(reading, 1));
  if (!Platform.isAndroid) await shot('reading');
  await send('From history');
  await shot('history');
  await visit(null);
  socket.snapshot(const []);
  await t.pump();
  await send('New conversation', fresh: true);
  await shot('newchat');
  await visit('demo');
  socket.snapshot(history);
  await t.pumpAndSettle();
  await send('While scrolling', fling: true);
  // A new reply in the background advances the 50-item socket window.
  // Each chat has its own centered origin inside a tall, variable-height turn.
  List<wire.TranscriptItem> report(String tag) => [
    for (var i = 0; i < 23; i++) ...[wire.UserItem('$tag Q$i'), wire.AssistantItem('$tag A$i')],
    wire.UserItem('$tag report'),
    for (var n = 0; n < 2; n++)
      wire.ToolItem('$tag-$n', 'time_now', const {}, ok: true, output: '$tag result $n'),
    wire.AssistantItem(
      [
        for (var n = 0; n < 10; n++)
          '## $tag section $n\n\n${'Reading $tag. ' * 30}\n\n```dart\nprint($n);\n```\n\n| ID | Status |\n| --- | --- |\n| $n | Ready |',
      ].join('\n\n'),
    ),
  ];
  final alpha = report('Alpha'), beta = report('Beta');
  Future<void> openReport(String id, List<wire.TranscriptItem> items, {int start = 0}) async {
    await visit(id);
    socket.frames.add(
      wire.Opened(
        id,
        items,
        running: false,
        requestId: socket.request,
        itemStart: start,
        turnStart: start ~/ 2,
      ),
    );
    await t.pumpAndSettle();
  }

  Future<double> readAt(double distance) async {
    scroll().position.pointerScroll(-distance);
    await t.pumpAndSettle();
    expect(scroll().mode, TranscriptScrollMode.detached);
    return scroll().offset;
  }

  await openReport('alpha', alpha);
  final a = await readAt(1100);
  await shot('alpha');
  await openReport('beta', beta);
  final b = await readAt(570);
  await shot('beta');
  for (var i = 0; i < 2; i++) {
    await openReport('alpha', alpha);
    expect(scroll().offset, closeTo(a, 1));
    await openReport('beta', beta);
    expect(scroll().offset, closeTo(b, 1));
  }
  final updated = [...alpha.skip(2), const wire.UserItem('Background'), const wire.AssistantItem('Updated')];
  await openReport('alpha', updated, start: 2);
  await shot('updated');
  debugPrint('${Platform.operatingSystem} turns: complex $a -> ${scroll().offset}, beta $b');
  expect(scroll().mode, TranscriptScrollMode.detached);
  expect(scroll().offset, closeTo(a, 1));
  await send('After report');
  await shot('after-report');
  // Use the demo HTTP paging endpoint, not a preloaded transcript. Two
  // newer windows must be fetched and joined before the old row can paint.
  List<wire.TranscriptItem> builds(int first) => [
    for (var i = first; i < first + 25; i++) ...[
      wire.UserItem('Review build #$i.'),
      wire.AssistantItem('Build #$i passed all checks.'),
    ],
  ];
  await openReport('demo', builds(1));
  final old = await readAt(480);
  const question = 'Review build #23.';
  final top = y(question);
  await shot('deep');
  for (var i = 0; i < 2; i++) {
    await openReport('beta', beta);
    await openReport('demo', builds(51), start: 100);
    for (var frame = 0; frame < 40 && find.text(question).evaluate().isEmpty; frame++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    expect(scroll().offset, closeTo(old, 1));
    expect(y(question), closeTo(top, 1));
    expect(find.text('Review build #75.'), findsNothing);
    debugPrint(
      '${Platform.operatingSystem} turns: deep $i $old -> ${scroll().offset} y=$top -> ${y(question)}',
    );
  }
  await shot('deep-return');
  await t.pumpWidget(const SizedBox.shrink());
}
