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
Future<void> _mount(WidgetTester t, List<TranscriptItem> items) async {
  final session = DemoSession('chat.new', Routes.conversation('demo'), AppStage.ready);
  addTearDown(session.dispose);
  session.groupTools.value = true;
  await t.pumpWidget(
    MaterialApp(
      theme: TinyrackTheme.light(),
      localizationsDelegates: appDelegates,
      home: Scaffold(
        body: ReadOnlyTranscript(session: session, items: items),
      ),
    ),
  );
  await t.pumpAndSettle();
}

void main() {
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
