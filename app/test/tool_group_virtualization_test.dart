import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/transcript_scroll.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

TranscriptController _controller(WidgetTester t) => t
    .widgetList<Scrollable>(find.byType(Scrollable))
    .map((w) => w.controller)
    .whereType<TranscriptController>()
    .single;

class _DelayedBackend extends DemoBackend {
  _DelayedBackend() : super('chat.new', {});
  final response = Completer<http.Response>();
  int requests = 0;
  @override
  http.Client get client => _client;
  late final http.Client _client = MockClient((request) {
    requests++;
    return response.future;
  });
}

Future<void> _mount(WidgetTester t, List<TranscriptItem> items, {_DelayedBackend? backend}) async {
  final session = DemoSession('chat.new', Routes.conversation('demo'), AppStage.ready);
  addTearDown(session.dispose);
  if (backend != null) {
    session.config = CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend);
    addTearDown(backend.client.close);
    addTearDown(backend.gate.dispose);
  }
  session.groupTools.value = true;
  await t.pumpWidget(
    MaterialApp(
      theme: TinyrackTheme.light(),
      localizationsDelegates: appDelegates,
      home: Scaffold(
        body: ReadOnlyTranscript(session: session, items: items, archiveId: backend == null ? null : 'demo'),
      ),
    ),
  );
  await t.pumpAndSettle();
}

void main() {
  for (final width in [390.0, 1024.0]) {
    testWidgets('loading masks are separated and cached steps reopen without flashing at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.reset);
      final backend = _DelayedBackend();
      await _mount(t, const [ToolGroupItem('a', 0, 6, 6)], backend: backend);
      final header = find.text('Tool calls: 6');
      await t.tap(header);
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      final masks = find.byType(TRSkeleton);
      expect(masks, findsNWidgets(6));
      final bounds = List.generate(6, (i) => t.getRect(masks.at(i)));
      for (var i = 1; i < bounds.length; i++) {
        expect(bounds[i].top, greaterThan(bounds[i - 1].bottom));
      }
      final top = t.getTopLeft(header);
      backend.response.complete(
        http.Response(
          jsonEncode({
            'item_start': 0,
            'turn_start': 0,
            'items': [
              for (var i = 0; i < 6; i++)
                {'type': 'tool', 'id': 't$i', 'name': 'env_exec', 'arguments': {}, 'ok': true},
            ],
          }),
          200,
        ),
      );
      await t.pumpAndSettle();
      expect(masks, findsNothing);
      expect(t.getTopLeft(header), top);
      for (var i = 0; i < 6; i++) {
        expect(t.getCenter(find.byKey(ValueKey('t$i'))).dy, closeTo(bounds[i].center.dy, 1));
      }
      await t.tap(header);
      await t.pumpAndSettle();
      await t.tap(header);
      await t.pump();
      expect(find.byType(TRSkeleton, skipOffstage: false), findsNothing);
      expect(backend.requests, 1);
      await t.pumpAndSettle();
    });
  }

  testWidgets('standalone and mixed spans count calls without loading details', (t) async {
    await _mount(t, const [
      ToolGroupItem('a', 0, 35, 33),
      AssistantItem('break'),
      ToolGroupItem('b', 36, 342, 339),
      ToolItem('c', 'example', {}, ok: true),
    ]);
    expect(find.text('Tool calls: 33'), findsOneWidget);
    expect(find.text('Tool calls: 340'), findsOneWidget);
    expect(find.byType(TRChatToolDisclosure), findsNWidgets(2));
  });
  testWidgets('large groups recycle rows, pin and collapse independently of repeated thought ids', (t) async {
    await _mount(t, [
      for (final n in [33, 339]) ...[
        const SummaryItem('shared', 'reasoning'),
        for (var i = 0; i < n; i++) ToolItem('$n-$i', 'example', const {}, ok: true, output: 'result $n-$i'),
        AssistantItem('answer $n'),
      ],
    ]);
    final header = find.text('Tool calls: 339');
    final disclosures = find.byType(TRChatToolDisclosure, skipOffstage: false);
    final scroll = _controller(t);
    final top = t.getTopLeft(header);
    await t.tap(header);
    await t.pumpAndSettle();
    expect(t.getTopLeft(header), top);
    expect(t.widgetList<TRChatToolDisclosure>(disclosures).first.open, isFalse);
    expect(disclosures.evaluate().length, inExclusiveRange(3, 60));
    final first = find.byKey(const ValueKey('339-0'));
    expect(first, findsOneWidget);
    await t.tap(first);
    await t.pumpAndSettle();
    expect(find.textContaining('result 339-0'), findsWidgets);
    scroll.jumpTo(4000);
    await t.pumpAndSettle();
    expect(first, findsNothing);
    expect(header.hitTestable(), findsOneWidget);
    expect(disclosures.evaluate().length, inExclusiveRange(3, 60));
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('339-338')), findsOneWidget);
    await t.tap(header);
    await t.pumpAndSettle();
    expect(disclosures, findsNWidgets(2));
    expect(t.getTopLeft(header), top);
  });
}
