import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_markdown.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/request_card.dart';
import 'package:unum_app/src/chat/transcript_scroll.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

class _Socket extends ChatConnection {
  _Socket(super.config) : super.transport();
  final frames = StreamController<CoreEvent>();
  @override
  Stream<CoreEvent> get events => frames.stream;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() => frames.close();
  String? current;
  late int request;
  @override
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) {
    current = id;
    request = requestId;
  }

  void snapshot(int start, int end, {bool running = false}) {
    frames.add(
      CoreEvent.fromJson({
        'type': 'opened',
        'id': current,
        'running': running,
        'request_id': request,
        'revision': 1,
        ..._page(start, end),
      }),
    );
  }
}

Map<String, dynamic> _page(int start, int end) => {
  'item_start': start * 2,
  'turn_start': start,
  'items': [
    for (var i = start; i < end; i++) ...[
      {'type': 'user', 'text': 'Question $i'},
      {'type': 'assistant', 'text': 'Answer $i'},
    ],
  ],
};

class _Backend implements LocalBackend {
  _Backend(this.demo);
  final DemoBackend demo;
  late _Socket socket;
  late void Function(String) navigate;
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => socket = _Socket(config);
  final requests = <int>[];
  final slices = <int>[];
  final responses = <Completer<http.Response>>[];
  final branchReply = Completer<http.Response>();
  final branches = <Object?>[];
  final branchPaths = <String>[];
  @override
  late final client = MockClient((req) async {
    if (req.url.path == '/api/conversations/demo/items') {
      final query = req.url.queryParameters;
      if (query['lazy_tools'] != 'true') {
        final before = int.parse(query['before']!);
        final start = before - int.parse(query['limit']!);
        slices.add(start);
        return http.Response(
          jsonEncode({
            'item_start': start,
            'turn_start': 1,
            'items': [
              for (var n = start; n < before; n++)
                if (n == 4 || n == 6)
                  {'type': 'summary', 'id': 'same', 'text': 'Reasoning at $n'}
                else
                  {
                    'type': 'tool',
                    'id': 't$n',
                    'name': 'env_exec',
                    'arguments': {'cmd': 'echo $n'},
                    'ok': true,
                    'output': 'done',
                  },
            ],
          }),
          200,
        );
      }
      expect(req.url.queryParameters['limit'], '50');
      expect(req.url.queryParameters['bounded_items'], 'true');
      requests.add(int.parse(req.url.queryParameters['before']!));
      final response = Completer<http.Response>();
      responses.add(response);
      return response.future;
    }
    if (req.url.path == '/api/conversations/demo/branch' ||
        req.url.path == '/api/conversations/demo/regenerate') {
      branchPaths.add(req.url.path);
      branches.add(jsonDecode(req.body));
      if (req.url.path.endsWith('/regenerate')) {
        return http.Response(
          jsonEncode({'id': 'demo', 'title': 'Test', 'created_at': 1, 'updated_at': 2}),
          200,
        );
      }
      return branchReply.future;
    }
    return http.Response.fromStream(await demo.client.send(http.Request(req.method, req.url)));
  });
}

Future<_Backend> _mount(WidgetTester t) async {
  final session = DemoSession('chat.markdown', Routes.conversation('demo'), AppStage.ready);
  final backend = _Backend(session.backend);
  session.config = CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend);
  final router = buildRouter(session);
  backend.navigate = (id) => router.go(Routes.conversation(id));
  addTearDown(session.dispose);
  addTearDown(router.dispose);
  addTearDown(backend.client.close);
  await t.pumpWidget(
    MaterialApp.router(
      routerConfig: router,
      theme: TinyrackTheme.light(),
      localizationsDelegates: appDelegates,
    ),
  );
  await t.pump(const Duration(milliseconds: 300));
  return backend;
}

Map<String, dynamic> _run(String status) => {
  'id': 'worker',
  'batch': 'batch',
  'model': 'small',
  'status': status,
  'steps': 1,
  'started_at': 1,
  'activity': [],
  'task': {'agent': 'review', 'title': 'Review', 'task': 'Read'},
};

const _request = {
  'type': 'request',
  'id': 'request',
  'state': {'state': 'pending'},
  'request': {
    'kind': 'choice',
    'question': 'Which?',
    'options': ['A', 'B'],
  },
};

void main() {
  testWidgets('compact history skips tools until expanded, then reads only visible slices', (t) async {
    // Deferred summaries expand inline on desktop rather than opening a mobile panel.
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1280, 720);
    addTearDown(t.view.reset);
    final b = await _mount(t);
    t.widget<ChatPage>(find.byType(ChatPage)).session.groupTools.value = true;
    b.socket.frames.add(
      CoreEvent.fromJson({
        'type': 'opened',
        'id': 'demo',
        'running': false,
        'request_id': b.socket.request,
        'revision': 1,
        'item_start': 2,
        'turn_start': 1,
        'items': [
          {'type': 'user', 'text': 'Request'},
          {'type': 'tool_group', 'start': 3, 'count': 10002, 'id': 't3', 'tools': 10000},
          {'type': 'assistant', 'text': 'Done'},
        ],
      }),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    await t.pump();
    expect(b.slices, isEmpty);
    expect(b.requests, [2]);
    b.responses.single.complete(http.Response(jsonEncode(_page(0, 1)), 200));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(b.slices, isEmpty);
    final header = find.byType(TRChatToolDisclosure).first;
    await t.tapAt(t.getTopLeft(header) + const Offset(40, 14));
    for (var i = 0; i < 30; i++) {
      await t.pump(const Duration(milliseconds: 16));
    }
    expect(b.slices, contains(3));
    expect(b.slices.length, lessThan(5));
    // A summary from a deferred page expands in its own slot, not a route.
    final thoughts = find.byWidgetPredicate((w) => w is TRChatToolDisclosure && w.label == 'Thought process');
    expect(thoughts, findsNWidgets(2));
    await t.tap(thoughts.first);
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(t.widget<TRChatToolDisclosure>(thoughts.first).open, isTrue);
    expect(t.widget<TRChatToolDisclosure>(thoughts.last).open, isFalse);
    expect(find.descendant(of: thoughts.first, matching: find.byType(ChatMarkdown)), findsOneWidget);
    expect(find.byType(TRChatToolDisclosure).evaluate().length, inInclusiveRange(2, 70));
    expect(t.takeException(), isNull);
  });

  test('partial snapshots keep route and active controls outside raw offsets', () {
    final opened = CoreEvent.fromJson({
      'type': 'opened',
      'id': 'demo',
      'running': true,
      'turn_start': 3,
      'item_start': 90,
      'latest_route': {'provider': 'local', 'model': 'small', 'effort': 'high'},
      'pending_requests': [_request],
      'active_runs': [_run('running')],
      'items': [
        {'type': 'assistant', 'text': 'tail'},
      ],
    }) as Opened;
    expect(opened.items.single, isA<AssistantItem>());
    expect(opened.pendingRequests.single.id, 'request');
    expect(opened.activeRuns.single.active, isTrue);
    expect(ModelSelection.restore(opened.items, latestRoute: opened.latestRoute)?.effort, 'high');
  });

  testWidgets('sidecar controls reconcile over a stale in-flight page without adding rows', (t) async {
    final b = await _mount(t);
    b.socket.frames.add(
      CoreEvent.fromJson({
        'type': 'opened',
        'id': 'demo',
        'running': false,
        'request_id': b.socket.request,
        'revision': 1,
        'turn_start': 1,
        'item_start': 4,
        'pending_requests': [_request],
        'active_runs': [_run('running')],
        'items': [
          {'type': 'assistant', 'text': 'tail'},
        ],
      }),
    );
    await t.pump();
    await t.pump();
    expect(b.requests, [4]);
    expect(find.byType(RequestCard), findsOneWidget);
    final history = find.byType(TRChatToolDisclosure);
    expect(history, findsNothing);
    b.socket.frames.add(SubagentEvent(SubagentRun.fromJson(_run('completed'))));
    b.socket.frames.add(const RequestUpdated('request', RequestDenied()));
    b.socket.frames.add(const ToolResultEvent('tool', true, 'done'));
    await t.pump();
    await t.pump();
    expect(history, findsNothing);
    expect(find.byType(RequestCard), findsNothing);
    b.responses.single.complete(
      http.Response(
        jsonEncode({
          'turn_start': 0,
          'item_start': 0,
          'items': [
            {'type': 'user', 'text': 'Go'},
            {'type': 'tool', 'id': 'tool', 'name': 'read', 'arguments': {}},
            {'type': 'subagent', 'run': _run('running')},
            _request,
          ],
        }),
        200,
      ),
    );
    await t.pumpAndSettle();
    expect(history, findsOneWidget);
    expect(t.widget<TRChatToolDisclosure>(history).status, TRChatToolStatus.succeeded);
    expect(
      t
          .widgetList<TRChatToolDisclosure>(find.byType(TRChatToolDisclosure))
          .where((w) => w.status == TRChatToolStatus.running),
      isEmpty,
    );
    expect(t.widget<RequestCard>(find.byType(RequestCard)).state, isA<RequestDenied>());
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('long live turns trim at a raw cursor and restore the previous page', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(0, 1, running: true);
    await t.pump();
    // Neither command feedback nor an off-window update advances the cursor.
    b.socket.frames.add(CommandResult('feedback'));
    b.socket.frames.add(SubagentEvent(SubagentRun.fromJson(_run('completed'))));
    for (var i = 0; i < 200; i++) {
      b.socket.frames.add(const AssistantStart());
      b.socket.frames.add(AssistantDelta('Step $i'));
    }
    b.socket.frames.add(const TurnDone());
    await t.pumpAndSettle();
    final view = find.byWidgetPredicate((w) => w is ScrollView && w.controller is TranscriptController);
    final pos = t.widget<ScrollView>(view).controller!.position;
    expect(pos.extentAfter, 0);
    expect(t.widgetList<ChatMarkdown>(find.byType(ChatMarkdown)).map((w) => w.data), contains('Step 199'));
    pos.pointerScroll(-pos.extentBefore);
    await t.pump();
    await t.pump();
    expect(b.requests, [64]);
    b.responses.single.complete(
      http.Response(
        jsonEncode({
          'turn_start': 0,
          'item_start': 0,
          'items': [
            {'type': 'user', 'text': 'Question 0'},
            {'type': 'assistant', 'text': 'Answer 0'},
            for (var i = 0; i < 62; i++) {'type': 'assistant', 'text': 'Step $i'},
          ],
        }),
        200,
      ),
    );
    await t.pumpAndSettle();
    pos.pointerScroll(-pos.extentBefore);
    await t.pumpAndSettle();
    expect(find.text('Question 0'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a failed restore releases the composer and never loops on a bad page', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(0, 25);
    await t.pumpAndSettle();
    final view = find.byWidgetPredicate((w) => w is ScrollView && w.controller is TranscriptController);
    final scroll = t.widget<ScrollView>(view).controller! as TranscriptController;
    scroll.position.pointerScroll(-460);
    await t.pumpAndSettle();
    for (final id in ['other', 'demo']) {
      b.navigate(id);
      await t.pump();
      await t.pump();
      b.socket.snapshot(id == 'demo' ? 25 : 0, id == 'demo' ? 50 : 25);
      await t.pump();
      await t.pump();
    }
    expect(b.requests, [50]);
    b.responses.single.complete(http.Response(jsonEncode(_page(15, 22)), 200));
    await t.pumpAndSettle();
    expect(find.text('Question 49').hitTestable(), findsOneWidget);
    expect(t.widget<TRChatComposer>(find.byType(TRChatComposer)).sendEnabled, isTrue);
    expect(b.requests, [50]);
    await t.pumpWidget(const SizedBox());
  });
  for (final leaveEarly in [false, true]) {
    testWidgets('restore the same paragraph outside the socket window (stale: $leaveEarly)', (t) async {
      final b = await _mount(t);
      Future<void> visit(String id, int first) async {
        b.navigate(id);
        await t.pump();
        await t.pump();
        b.socket.snapshot(first, first + 25);
        await t.pump();
        await t.pump();
      }

      ScrollPosition position() => t
          .widget<ScrollView>(
            find.byWidgetPredicate((w) => w is ScrollView && w.controller is TranscriptController),
          )
          .controller!
          .position;
      b.socket.snapshot(0, 25);
      await t.pumpAndSettle();
      position().pointerScroll(-480);
      await t.pumpAndSettle();
      final target = find.text('Question 22');
      final original = t.getTopLeft(target).dy;
      await visit('other', 0);
      await visit('demo', 50);
      expect(b.requests, [100]);
      expect(find.text('Question 74'), findsNothing);
      if (leaveEarly) {
        await visit('other', 0);
        await visit('demo', 50);
        expect(b.requests, [100, 100]);
        b.responses.first.complete(http.Response(jsonEncode(_page(25, 50)), 200));
        await t.pump();
        await t.pump();
        expect(b.requests, [100, 100]);
      }
      b.responses.last.complete(http.Response(jsonEncode(_page(25, 50)), 200));
      for (var i = 0; i < 6; i++) {
        await t.pump();
      }
      expect(b.requests.last, 50);
      b.responses.last.complete(http.Response(jsonEncode(_page(0, 25)), 200));
      await t.pumpAndSettle();
      expect(t.getTopLeft(target).dy, closeTo(original, 1));
      expect(find.text('Question 74'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('search loads pages to an absolute message and rebases the same virtual viewport', (t) async {
    final session = DemoSession('chat.markdown', Routes.conversation('demo'), AppStage.ready);
    final b = _Backend(session.backend);
    session.config = CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: b);
    addTearDown(session.dispose);
    addTearDown(b.client.close);
    final index = ValueNotifier<int?>(21);
    addTearDown(index.dispose);
    await t.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.light(),
        localizationsDelegates: appDelegates,
        builder: (_, child) => Material(
          child: TRAppShell(main: TRAppShellMain(child: child!)),
        ),
        home: ValueListenableBuilder<int?>(
          valueListenable: index,
          builder: (_, value, _) => ChatPage(session: session, conversationId: 'demo', searchIndex: value),
        ),
      ),
    );
    await t.pump(const Duration(milliseconds: 300));
    b.socket.snapshot(50, 75);
    await t.pump(const Duration(milliseconds: 300));
    // The floating composer can change the viewport during the first frames.
    // Wait for the actual history request, not a fixed layout pass count.
    Future<void> waitForPage(int count) async {
      for (var i = 0; i < 12 && b.requests.length < count; i++) {
        await t.pump(const Duration(milliseconds: 16));
      }
    }

    await waitForPage(1);
    expect(b.requests, [100]);
    b.responses.single.complete(http.Response(jsonEncode(_page(25, 50)), 200));
    await waitForPage(2);
    expect(b.requests, [100, 50]);
    final page = _page(0, 25);
    (page['items'] as List)[3]['text'] = ' ';
    b.responses.last.complete(http.Response(jsonEncode(page), 200));
    await t.pumpAndSettle();
    final match = find.byKey(const ValueKey('transcript-match'));
    expect(
      find.descendant(
        of: match,
        matching: find.byWidgetPredicate((w) => w is ChatMarkdown && w.data == 'Answer 10'),
      ),
      findsOneWidget,
    );
    expect(match.hitTestable(), findsOneWidget);
    expect(find.text('Question 70'), findsNothing);
    index.value = 140;
    await t.pumpAndSettle();
    expect(find.descendant(of: match, matching: find.text('Question 70')).hitTestable(), findsOneWidget);
    index.value = null;
    await t.pumpAndSettle();
    expect(match, findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('opening a page skips building offscreen answers before the latest turn', (t) async {
    final b = await _mount(t);
    final built = <String>{};
    final previous = debugOnRebuildDirtyWidget;
    addTearDown(() => debugOnRebuildDirtyWidget = previous);
    debugOnRebuildDirtyWidget = (element, rebuilt) {
      if (element.widget case ChatMarkdown(:final data)) built.add(data);
      previous?.call(element, rebuilt);
    };
    b.socket.snapshot(0, 25);
    await t.pumpAndSettle();
    expect(built, contains('Answer 24'));
    expect(built, isNot(contains('Answer 0')));
    expect(find.text('Question 24').hitTestable(), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  for (final start in [0, 25]) {
    testWidgets('mixed rows keep the measured range when scrolling back (start $start)', (t) async {
      final b = await _mount(t);
      final page = _page(start, start + 12);
      final items = page['items'] as List;
      for (var i = 1; i < items.length; i += 2) {
        if (i % 8 == 3) items[i]['text'] = 'A lengthy response. ' * 24;
      }
      b.socket.frames.add(
        CoreEvent.fromJson({
          'type': 'opened',
          'id': 'demo',
          'running': false,
          'request_id': b.socket.request,
          'revision': 1,
          ...page,
        }),
      );
      await t.pumpAndSettle();
      final pos = t
          .widget<ScrollView>(
            find.byWidgetPredicate((w) => w is ScrollView && w.controller is TranscriptController),
          )
          .controller!
          .position;
      expect(pos.extentAfter, 0);
      final end = pos.maxScrollExtent;
      // The latest turn is the origin. Earlier turns occupy negative offsets.
      expect(pos.extentBefore, greaterThan(1000));
      expect(pos.minScrollExtent, lessThan(0));
      expect(find.text('Question ${start + 11}').hitTestable(), findsOneWidget);
      var drift = 0.0;
      for (var step = 0; step < 100 && pos.extentBefore > 0; step++) {
        pos.pointerScroll(-240);
        await t.pump();
        drift = (pos.maxScrollExtent - end).abs().clamp(drift, double.infinity);
      }
      expect(pos.extentBefore, closeTo(0, 1));
      expect(find.text('Question $start'), findsOneWidget);
      expect(drift, lessThan(1), reason: 'measured end was $end');
      if (start > 0) {
        expect(b.requests, [start * 2]);
        b.responses.single.complete(http.Response(jsonEncode(_page(0, start)), 200));
        await t.pumpAndSettle();
      }
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final start in [0, 25]) {
    testWidgets('an earlier activity group opens downward from its header (start $start)', (t) async {
      final b = await _mount(t);
      t.widget<ChatPage>(find.byType(ChatPage)).session.groupTools.value = true;
      b.socket.frames.add(
        Opened(
          'demo',
          [
            for (var i = 0; i < 12; i++) ...[
              UserItem('Question $i'),
              if (i == 8)
                for (var n = 0; n < 6; n++) ToolItem('tool$n', 'example', const {}, ok: true, output: 'ok'),
              AssistantItem('Answer $i'),
            ],
          ],
          running: false,
          itemStart: start * 2,
          turnStart: start,
          requestId: b.socket.request,
          revision: 1,
        ),
      );
      await t.pumpAndSettle();
      final pos = t
          .widget<ScrollView>(
            find.byWidgetPredicate((w) => w is ScrollView && w.controller is TranscriptController),
          )
          .controller!
          .position;
      final group = find.byType(TRChatToolDisclosure);
      for (var i = 0; i < 40 && group.hitTestable().evaluate().isEmpty; i++) {
        pos.pointerScroll(-60);
        await t.pump();
      }
      pos.pointerScroll(-120);
      await t.pumpAndSettle();
      expect(pos.pixels, lessThan(0));
      final header = group.first;
      final top = t.getTopLeft(header).dy;
      final height = t.getSize(header).height;
      final before = t.getTopLeft(find.text('Question 8')).dy;
      for (final opening in [true, false]) {
        await t.tapAt(t.getTopLeft(header) + Offset(40, height / 2));
        for (var i = 0; i < 40; i++) {
          await t.pump(const Duration(milliseconds: 16));
          expect(t.getTopLeft(header).dy, closeTo(top, 1), reason: 'opening $opening, frame $i');
        }
        expect(t.getTopLeft(find.text('Question 8')).dy, closeTo(before, 1));
        expect(t.getSize(header).height, opening ? greaterThan(height + 50) : closeTo(height, 1));
      }
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('an older page arriving during the animation keeps the header in place', (t) async {
    final b = await _mount(t);
    t.widget<ChatPage>(find.byType(ChatPage)).session.groupTools.value = true;
    b.socket.frames.add(
      Opened(
        'demo',
        [
          for (var i = 0; i < 12; i++) ...[
            UserItem('Question $i'),
            if (i == 1)
              for (var n = 0; n < 6; n++) ToolItem('tool$n', 'example', const {}, ok: true, output: 'ok'),
            AssistantItem('Answer $i'),
          ],
        ],
        running: true,
        itemStart: 50,
        turnStart: 25,
        requestId: b.socket.request,
        revision: 1,
      ),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    final pos = t
        .widget<ScrollView>(
          find.byWidgetPredicate((w) => w is ScrollView && w.controller is TranscriptController),
        )
        .controller!
        .position;
    final group = find.byType(TRChatToolDisclosure);
    for (var i = 0; i < 80 && (group.evaluate().isEmpty || t.getTopLeft(group.first).dy < 200); i++) {
      pos.pointerScroll(-40);
      await t.pump();
    }
    await t.pump(const Duration(milliseconds: 100));
    expect(b.requests, isNotEmpty);
    expect(b.responses.last.isCompleted, isFalse);
    final header = group.first;
    final top = t.getTopLeft(header).dy;
    await t.tapAt(t.getTopLeft(header) + const Offset(40, 14));
    for (var i = 0; i < 40; i++) {
      if (i == 4) b.responses.last.complete(http.Response(jsonEncode(_page(0, 25)), 200));
      b.socket.frames.add(AssistantDelta('\n\nStream $i'));
      await t.pump(const Duration(milliseconds: 16));
      expect(t.getTopLeft(header).dy, closeTo(top, 1), reason: 'frame $i');
    }
    expect(pos.minScrollExtent, lessThan(-1500));
    await t.pumpWidget(const SizedBox());
  });

  test('legacy opens cover the full transcript', () {
    final opened =
        CoreEvent.fromJson({'type': 'opened', 'id': 'demo', 'running': false, 'items': []}) as Opened;
    expect((opened.itemStart, opened.turnStart), (0, 0));
  });
  testWidgets('grouped tools trigger fill; a non-advancing page stops automatic requests', (t) async {
    final b = await _mount(t);
    b.socket.frames.add(
      Opened(
        'demo',
        [
          const UserItem('Check the logs'),
          for (var i = 0; i < 30; i++) ToolItem('$i', 'read', {}, ok: true, output: 'ok'),
          const AssistantItem('Done'),
        ],
        running: false,
        itemStart: 10,
        turnStart: 5,
        requestId: b.socket.request,
        revision: 1,
      ),
    );
    await t.pump();
    await t.pump();
    expect(b.requests, [10]);
    b.responses.single.complete(http.Response(jsonEncode(_page(5, 5)), 200));
    await t.pumpAndSettle();
    expect(find.text('Retry').hitTestable(), findsOneWidget);
    expect(b.requests, [10]);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('short pages fill the viewport, refill on resize, and stop at the start', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(20, 21);
    await t.pump();
    await t.pump();
    final pos = t
        .widget<CustomScrollView>(
          find.byWidgetPredicate((w) => w is CustomScrollView && w.controller is TranscriptController),
        )
        .controller!
        .position;
    var cursor = 20;
    Future<void> older() async {
      expect(b.requests.last, cursor * 2);
      b.responses.last.complete(http.Response(jsonEncode(_page(cursor - 1, cursor)), 200));
      cursor--;
      for (var i = 0; i < 6; i++) {
        await t.pump();
      }
    }

    while (cursor > 0 && !b.responses.last.isCompleted) {
      await older();
    }
    expect(b.requests.length, inInclusiveRange(2, 8));
    expect(pos.extentBefore, greaterThanOrEqualTo(pos.viewportDimension * .5));
    expect(pos.extentAfter, 0);
    expect(find.text('Question 20').hitTestable(), findsOneWidget);
    await t.binding.setSurfaceSize(const Size(800, 1400));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pump();
    await t.pump();
    await t.pump();
    expect(b.responses.last.isCompleted, isFalse);
    b.responses.last.complete(http.Response(jsonEncode(_page(0, cursor)), 200));
    await t.pumpAndSettle();
    expect(pos.extentBefore, greaterThanOrEqualTo(pos.viewportDimension * .5));
    expect(pos.extentAfter, 0);
    expect(find.text('Question 20').hitTestable(), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('only the previous reply can be forked while streaming', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(0, 2, running: true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    b.socket.frames.add(const AssistantDelta(' live'));
    await t.pump();
    Finder action(String label) => find.byWidgetPredicate((w) => w is TRIconButton && w.label == label);
    expect(action('Regenerate answer'), findsNothing);
    expect(action('Branch from here'), findsOneWidget);
    await t.tap(action('Branch from here'));
    await t.pump();
    expect(b.branchPaths, ['/api/conversations/demo/branch']);
    expect(b.branches, [
      {'turn': 0, 'regenerate': false},
    ]);
    b.branchReply.complete(http.Response('{}', 400));
    await t.pump();
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('short tail: load once, preserve live text, use absolute turn for branch', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(26, 27, running: true);
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    await t.pump();
    final button = find.text('Load more');
    expect(button, findsNothing);
    await t.pump();
    expect(b.requests, [52]);
    expect(find.byWidgetPredicate((w) => w is TRIconButton && w.label == 'Branch from here'), findsNothing);
    b.socket.frames.add(const AssistantDelta(' live'));
    b.responses.single.complete(http.Response(jsonEncode(_page(0, 26)), 200));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    b.socket.frames.add(const TurnDone());
    await t.pumpAndSettle();
    expect(button, findsNothing);
    expect(
      t.widgetList<ChatMarkdown>(find.byType(ChatMarkdown)).map((w) => w.data),
      contains('Answer 26 live'),
    );
    final branch = t
        .widgetList<TRIconButton>(find.byType(TRIconButton))
        .lastWhere((w) => w.label == 'Branch from here');
    branch.onPressed!();
    await t.pump();
    const status = 'Creating a new chat…';
    expect(find.text(status), findsNothing);
    expect(find.bySemanticsLabel(status), findsOneWidget);
    expect(t.widget<TRSpinner>(find.byType(TRSpinner)).uiSize, TRVisualSize.sm);
    branch.onPressed!();
    b.branchReply.complete(http.Response('{}', 400));
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel(status), findsNothing);
    expect(b.branches, [
      {'turn': 26, 'regenerate': false},
    ]);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('editing a paged prompt submits the absolute turn after confirmation only', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(27, 38);
    await t.pumpAndSettle();
    final edit = t
        .widgetList<TRIconButton>(find.byType(TRIconButton))
        .lastWhere((w) => w.label == 'Edit message');
    edit.onPressed!();
    await t.pumpAndSettle();
    final input = find.descendant(of: find.byType(TRDialog), matching: find.byType(EditableText));
    expect(t.widget<EditableText>(input).controller.text, 'Question 37');
    await t.enterText(input, 'Revised');
    await t.pumpAndSettle();
    expect(b.branches, isEmpty);
    expect(b.branchPaths, isEmpty);
    await t.tap(find.widgetWithText(TRButton, 'Send edit'));
    await t.pumpAndSettle();
    expect(b.branches, [
      {'turn': 37, 'regenerate': true, 'edited_text': 'Revised', 'keep_attachments': []},
    ]);
    expect(b.branchPaths, ['/api/conversations/demo/regenerate']);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('regenerate targets the absolute turn before any history has been loaded', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(27, 38);
    await t.pumpAndSettle();
    final regenerate = t
        .widgetList<TRIconButton>(find.byType(TRIconButton))
        .lastWhere((w) => w.label == 'Regenerate answer');
    regenerate.onPressed!();
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(TRButton, 'Regenerate answer'));
    await t.pumpAndSettle();
    expect(b.branches, [
      {'turn': 37, 'regenerate': true},
    ]);
    expect(b.branchPaths, ['/api/conversations/demo/regenerate']);
    expect(b.requests, isEmpty);
    b.socket.frames.add(
      CoreEvent.fromJson({
        'type': 'opened',
        'id': 'demo',
        'revision': 2,
        'running': true,
        'item_start': 74,
        'turn_start': 37,
        'items': [
          {'type': 'user', 'text': 'Question 37'},
        ],
      }),
    );
    b.socket.frames.add(CoreEvent.fromJson({'type': 'assistant_delta', 'text': 'Replacement'}));
    b.socket.frames.add(CoreEvent.fromJson({'type': 'turn_done', 'stopped': false}));
    await t.pumpAndSettle();
    expect(find.text('Question 37'), findsOneWidget);
    expect(t.widgetList<ChatMarkdown>(find.byType(ChatMarkdown)).map((w) => w.data), ['Replacement']);
    // The replacement alone leaves room for older turns. Complete the mock
    // read so its HTTP timeout cannot outlive this test.
    if (b.requests.isNotEmpty) {
      expect(b.requests, [74]);
      b.responses.single.complete(http.Response(jsonEncode(_page(0, 37)), 200));
    }
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('scrolling up preserves the visible anchor through consecutive prepends', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(50, 65);
    await t.pumpAndSettle();
    final view = t.widget<CustomScrollView>(
      find.byWidgetPredicate((w) => w is CustomScrollView && w.controller is TranscriptController),
    );
    final pos = view.controller!.position;
    expect(pos.extentAfter, 0);
    for (final turn in [50, 25]) {
      pos.jumpTo(pos.minScrollExtent + 90);
      // Let Android's viewport stretch settle before capturing the anchor.
      // A single large pump only starts the stretch recovery animation.
      await t.dragFrom(const Offset(450, 220), const Offset(0, 140));
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      await t.pump();
      final anchor = find.text('Question $turn');
      final y = t.getTopLeft(anchor).dy;
      expect(b.requests.last, turn * 2);
      b.responses.last.complete(http.Response(jsonEncode(_page(turn - 25, turn)), 200));
      await t.pumpAndSettle();
      expect(t.getTopLeft(anchor).dy, closeTo(y, 1.0));
      expect(pos.extentBefore, greaterThan(500));
    }
    expect(b.requests, [100, 50]);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('reconnect invalidates a pending page even with the same cursor; retry after error', (t) async {
    final b = await _mount(t);
    b.socket.snapshot(1, 2);
    await t.pump();
    await t.pump();
    final button = find.text('Retry');
    expect(b.requests, [2]);
    b.socket.frames.add(const CoreError(ChatConnection.disconnected));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    b.socket.snapshot(1, 2);
    await t.pump();
    await t.pump();
    expect(b.requests, [2, 2]);
    b.responses.first.complete(http.Response(jsonEncode(_page(0, 1)), 200));
    b.responses.last.complete(http.Response('{}', 404));
    await t.pumpAndSettle();
    expect(find.text('Question 0'), findsNothing);
    await t.tap(button);
    await t.pump();
    expect(b.requests, [2, 2, 2]);
    b.responses.last.complete(http.Response(jsonEncode(_page(0, 1)), 200));
    await t.pumpAndSettle();
    expect(button, findsNothing);
    await t.dragFrom(const Offset(450, 220), const Offset(0, 200));
    await t.pumpAndSettle();
    expect(find.text('Question 0'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
