import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:unum_app/src/router.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/chat/attachments.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/archive_page.dart';
import 'package:unum_app/src/session.dart';

class _Api implements CoreApi {
  @override
  final config = CoreConfig(baseUrl: 'https://demo.invalid', token: null);
  @override
  Future<TranscriptPage> archivedItems(String id, {int? before}) async => TranscriptPage([
    const UserItem(
      'Review',
      attachments: [
        ChatAttachment('a', 'notes.md', 'text/plain', 32, null, null),
        ChatAttachment('b', 'plan.md', 'text/plain', 32, null, null),
      ],
    ),
    SubagentItem(
      SubagentRun.fromJson({
        'id': 'agent',
        'batch': 'batch',
        'status': 'completed',
        'model': 'demo',
        'steps': 2,
        'started_at': 1,
        'finished_at': 2,
        'task': {'agent': 'review', 'title': 'Long title ' * 15, 'task': 'Task'},
        'response': 'FirstFinal',
        'result': 'Final',
        'activity': [
          for (var i = 0; i < 2; i++) {'tool': 'read', 'response_offset': 5, 'ok': true, 'output': 'ok'},
        ],
      }),
    ),
    for (var i = 0; i < 12; i++) ...[UserItem('Question $i'), const AssistantItem('Answer')],
  ]);
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('$invocation');
}

class _Session extends AppSession {
  _Session() : super.demo();
  @override
  final api = _Api();
}

void main() {
  testWidgets('desktop galleries restore and close independently across conversations', (t) async {
    SharedPreferences.setMockInitialValues({});
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1440, 960);
    addTearDown(t.view.reset);
    final session = Scenario.find('chat.attachments')!.create();
    addTearDown(session.dispose);
    Future<void> mount() async {
      await t.pumpWidget(
        LocaleScope(
          notifier: LocaleController.preview(const Locale('en')),
          child: UnumApp(session: session),
        ),
      );
      await t.pumpAndSettle();
    }

    await mount();
    await t.tap(find.text('summary.md').first);
    await t.pumpAndSettle();
    expect(find.byType(TRSplitView), findsOneWidget);
    expect(session.drafts.panel('demo')?['selected'], 'summary');
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await t.pumpAndSettle();
    expect(session.drafts.panel('demo')?['selected'], 'report');
    Future<void> go(String path) async {
      GoRouter.of(t.element(find.byType(TRChatComposer))).go(path);
      await t.pumpAndSettle();
    }

    await go(Routes.chat);
    expect(find.byType(TRSplitView), findsNothing);
    expect(find.text('review-2026-12-19.md'), findsNothing);
    session.backend.history['other'] = [
      const AssistantAttachmentItem(
        ChatAttachment('summary', 'summary.md', 'text/markdown', 128, null, null),
      ),
    ];
    await go(Routes.conversation('other'));
    expect(find.byType(TRSplitView), findsNothing);
    await t.tap(find.text('summary.md').first);
    await t.pumpAndSettle();
    expect(session.drafts.panel('other')?['selected'], 'summary');
    await go(Routes.conversation('demo'));
    expect(find.text('3 / 4'), findsOneWidget);
    final history = session.backend.history['demo']!;
    history.insert(
      0,
      const AssistantAttachmentItem(ChatAttachment('earlier', 'first.txt', 'text/plain', 3, null, null)),
    );
    history.add(const AssistantAttachmentItem(ChatAttachment('new', 'new.txt', 'text/plain', 3, null, null)));
    session.activity.resources.changes.value = {'files', 'gallery'};
    await t.pump(const Duration(milliseconds: 200));
    await t.pumpAndSettle();
    expect(find.text('4 / 6'), findsOneWidget);
    expect(session.drafts.panel('demo')?['selected'], 'report');
    await t.pumpWidget(const SizedBox.shrink());
    await mount();
    expect(find.byType(TRSplitView), findsOneWidget);
    expect(find.text('4 / 6'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.pumpAndSettle();
    expect(session.drafts.panel('demo')?['selected'], 'summary');
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(session.drafts.panel('demo'), isNull);
    await go(Routes.conversation('other'));
    expect(find.byType(TRSplitView), findsOneWidget);
    await go(Routes.conversation('demo'));
    expect(find.byType(TRSplitView), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('long session title truncates on one line without its own surface', (t) async {
    SharedPreferences.setMockInitialValues({});
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    final session = Scenario.find('chat.long')!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(UnumApp(session: session));
    await t.pumpAndSettle();
    final title = find.descendant(
      of: find.byType(TRPaneHeader),
      matching: find.text(session.conversations!.first.title),
    );
    final text = t.widget<Text>(title);
    expect(text.maxLines, 1);
    expect(text.overflow, TextOverflow.ellipsis);
    final box = t.renderObject<RenderBox>(title);
    expect(box.getMaxIntrinsicWidth(double.infinity), greaterThan(box.size.width));
    expect(find.ancestor(of: title, matching: find.byType(BackdropFilter)), findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('desktop agent inspector closes the floating list', (t) async {
    SharedPreferences.setMockInitialValues({});
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 800);
    addTearDown(t.view.reset);
    final session = Scenario.find('chat.agents')!.create();
    addTearDown(session.dispose);
    await t.pumpWidget(UnumApp(session: session));
    Future<void> settle() async {
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      await t.pump();
    }

    await settle();
    await t.tap(find.byKey(const ValueKey('agents-pill')));
    await settle();
    final live = find.descendant(of: find.byType(TRPopover), matching: find.byKey(const ValueKey('agent-2')));
    await t.tap(live);
    await settle();
    expect(live, findsNothing);
    expect(find.bySemanticsLabel('Stop agent'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('mobile chat keeps its scrolled header after closing a live inspector', (t) async {
    SharedPreferences.setMockInitialValues({});
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 740);
    addTearDown(t.view.reset);
    final session = Scenario.find('chat.agents')!.create();
    addTearDown(session.dispose);
    final history = session.backend.history['demo']!;
    history.insert(0, UserItem('Earlier message ' * 120));
    history[history.indexWhere((item) => item is SubagentItem && item.run.id == 'agent-2')] = SubagentItem(
      SubagentRun.fromJson({
        'id': 'agent-2',
        'batch': 'mobile',
        'model': 'demo',
        'status': 'running',
        'steps': 1,
        'started_at': 1,
        'activity': [],
        'task': {'agent': 'review', 'title': 'Mobile', 'task': 'Review'},
        'response': 'Streaming long reply. ' * 200,
      }),
    );
    await t.pumpWidget(UnumApp(session: session));
    Future<void> settle() async {
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      await t.pump();
    }

    await settle();
    final row = find.byKey(const ValueKey('agent-2'));
    expect(row, findsNothing);
    expect(find.byKey(const ValueKey('agent-history-mobile')), findsNothing);
    await t.tap(find.byKey(const ValueKey('agent-history-release')));
    await settle();
    final list = find.ancestor(of: row, matching: find.byType(Scrollable)).first;
    final position = t.state<ScrollableState>(list).position;
    position.jumpTo(position.pixels + t.getTopLeft(row).dy - 320);
    await settle();
    final title = find.text(session.conversations!.first.title);
    void expectPinnedTitle() {
      expect(title, findsOneWidget);
      final pane = find.ancestor(of: title, matching: find.byType(TRFloatingPane)).first;
      final floating = t.widget<TRFloatingPane>(pane);
      expect(floating.keepTitle, isTrue);
      expect(floating.titleSurface, isFalse);
      expect(
        t.getRect(title).bottom,
        lessThanOrEqualTo(
          t.getRect(find.ancestor(of: title, matching: find.byType(TRPaneHeader)).first).bottom,
        ),
      );
    }

    expect(position.extentBefore, greaterThan(80));
    expectPinnedTitle();
    final before = position.pixels;
    await t.tap(row);
    await settle();
    expect(find.byType(TRSelect<String>), findsWidgets);
    final inspector = t.widget<ListView>(find.byType(ListView).last).controller!.position;
    expect(inspector.extentAfter, greaterThan(0));
    expect(inspector.pixels, 0);
    await t.binding.handlePopRoute();
    await settle();
    expect(position.pixels, before);
    expectPinnedTitle();
    // The live dock offers the same inspector even far from the batch.
    await t.tap(find.byKey(const ValueKey('agents-pill')));
    await settle();
    final live = find.descendant(of: find.byType(TRDrawer), matching: row);
    await t.tap(live);
    await settle();
    expect(find.byType(TRSelect<String>), findsNothing);
    expect(find.bySemanticsLabel('Stop agent'), findsOneWidget);
    expect(find.byType(TRDrawer, skipOffstage: false), findsNothing);
    await t.binding.handlePopRoute();
    await settle();
    expect(find.byType(TRDrawer), findsNothing);
    expect(position.pixels, before);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('archive and inspector share an inset scrolling list and one-line header', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(390, 844);
    addTearDown(t.view.reset);
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: ArchiveViewer(session: session, id: 'a', title: 'Archive ' * 20),
        ),
      ),
    );
    await t.pumpAndSettle();
    void checkHeader() {
      final header = find.byType(TRPaneHeader).last;
      expect(t.getSize(header).height, TRPaneHeader.restingHeightOf(t.element(header)));
      expect(t.getRect(find.byType(ListView).last).top, t.getRect(header).top);
    }

    checkHeader();
    final grid = find.byType(AttachmentGrid);
    final cards = find.descendant(of: grid, matching: find.byType(TRCard));
    expect(cards, findsNWidgets(2));
    expect(t.getRect(cards.first).top, greaterThan(t.getRect(find.byType(TRPaneHeader)).bottom));
    expect(t.getRect(cards.last).top, t.getRect(cards.first).top);
    expect(t.getRect(cards.last).left - t.getRect(cards.first).right, TRSpacing.small);
    expect(
      t.getRect(find.byType(TRChatUserBubble).first).top - t.getRect(cards.last).bottom,
      TRSpacing.small,
    );
    await t.drag(find.byType(ListView), const Offset(0, -125));
    await t.pumpAndSettle();
    checkHeader();
    await t.tap(find.byKey(const ValueKey('agent-history-batch')));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey('agent')), findsOneWidget);
    expect(find.byType(TRSelect<String>), findsNothing);
    checkHeader();
    final answers = t.widgetList<StreamingReply>(find.byType(StreamingReply));
    expect(answers.map((a) => a.text), ['First', 'Final']);
    expect(answers.last.complete, isTrue);
    expect(find.byType(TRChatToolDisclosure), findsOneWidget);
    session.groupTools.value = false;
    await t.pumpAndSettle();
    expect(find.byType(TRChatToolDisclosure), findsNWidgets(2));
  });
}
