import 'package:unum_app/src/files/thumbnail.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity;

import 'dart:async';

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:unum_app/src/chat/action_facts.dart';
import 'package:unum_app/src/chat/chat_layout.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/queue_panel.dart';
import 'package:unum_app/src/chat/chat_setup.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/reply_fade.dart';
import 'package:unum_app/src/chat/request_card.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
import 'package:unum_app/src/chat/transcript_scroll.dart';
import 'package:unum_app/src/chat/attachments.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show InlineError;

Finder get _queuePill => find.byKey(const ValueKey('queue-pill'));

class _Backend extends DemoBackend {
  _Backend() : super('chat.new', {});
  final sockets = <_Socket>[];
  Completer<void>? handshake;

  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) {
    final socket = _Socket(config, onReceive)..handshake = handshake;
    sockets.add(socket);
    return socket;
  }
}

class _Socket extends ChatConnection {
  _Socket(super.config, void Function()? receive) : super.transport(onReceive: receive);
  final frames = StreamController<CoreEvent>();
  final opens = <int>[];
  final writes = <String>[];
  final adds = <QueuedMessage>[];
  final changes = <QueueChange>[];
  @override
  void queueAdd(QueuedMessage message) => adds.add(message);
  @override
  void queueChange(QueueChange change) => changes.add(change);

  @override
  Stream<CoreEvent> get events => frames.stream;
  Completer<void>? handshake;
  @override
  Future<void> connect() async => handshake?.future;
  @override
  Future<void> close() => frames.close();
  @override
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) {
    expectSync(id, 'demo');
    opens.add(requestId);
  }

  void snapshot(
    List<TranscriptItem> items, {
    bool running = false,
    int? request,
    int turnStart = 0,
    TurnActivity? activity,
    Goal? goal,
  }) {
    onReceive?.call();
    frames.add(
      Opened(
        'demo',
        items,
        running: running,
        turnStart: turnStart,
        itemStart: turnStart * 2,
        requestId: request ?? opens.single,
        revision: 0,
        activity: activity,
        goal: goal,
      ),
    );
  }

  @override
  void send(String text, {ModelSelection? selection, List<ChatAttachment> attachments = const []}) =>
      writes.add('send:$text');
  Goal? replacement;
  @override
  void execute(ChatCommand command, String instructions, ModelSelection? selection, {Goal? replaceGoal}) {
    replacement = replaceGoal;
    writes.add(command == ChatCommand.goal ? 'goal:$instructions' : 'command:${command.name}');
  }

  @override
  void choose(String request, int option) => writes.add('choose:$option');
  @override
  void dismiss(String request) => writes.add('dismiss');
  @override
  void stop() => writes.add('stop');
}

Future<_Backend> _mount(WidgetTester tester, {bool adaptive = false, bool followUp = false}) async {
  final backend = _Backend();
  if (followUp) (backend.resources['/api/settings/chat'] as Map)['defaultSendMode'] = 'follow-up';
  final session = DemoSession('chat.new', Routes.conversation('demo'), AppStage.ready)
    ..config = CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend);
  final router = buildRouter(session);
  addTearDown(session.dispose);
  addTearDown(router.dispose);
  addTearDown(backend.client.close);
  addTearDown(backend.gate.dispose);
  await tester.pumpWidget(
    MaterialApp.router(
      routerConfig: router,
      builder: adaptive ? (_, child) => AppDensity(child: child!) : null,
      theme: TinyrackTheme.light(),
      localizationsDelegates: appDelegates,
    ),
  );
  await tester.pump();
  await tester.pump();
  return backend;
}

TRChatComposer _composer(WidgetTester tester) => tester.widget<TRChatComposer>(find.byType(TRChatComposer));

void _resume(WidgetTester tester) {
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
}

void main() {
  for (final size in [30, 5]) {
    testWidgets('opening a long chat keeps file sends of $size intact', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 4000);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final files = [
        for (var i = 0; i < 30; i++) ChatAttachment('f$i', '$i.zip', 'application/zip', 1, null, null),
      ];
      final socket = (await _mount(t)).sockets.single;
      socket.snapshot([
        const UserItem('Send the drafts'),
        for (var i = 0; i < files.length; i += size) ...[
          ToolItem('send-$i', 'file_send', const {}, ok: true, output: 'OK'),
          for (final file in files.skip(i).take(size)) AssistantAttachmentItem(file),
        ],
        const AssistantItem('Sent'),
      ]);
      await t.pumpAndSettle();
      // Rows above the layout seam mount in reverse; compare what is on screen.
      double top(Element e) => t.getTopLeft(find.byWidget(e.widget)).dy;
      final grids = find.byType(AttachmentGrid).evaluate().toList()..sort((a, b) => top(a).compareTo(top(b)));
      expect(grids.map((e) => (e.widget as AttachmentGrid).files.map((f) => f.id).toList()), [
        for (var i = 0; i < files.length; i += size) files.skip(i).take(size).map((f) => f.id).toList(),
      ]);
      expect(find.byType(TRChatToolDisclosure, skipOffstage: false), findsNWidgets(files.length ~/ size));
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('open failure blocks writes and recovers on a fresh socket', (t) async {
    final b = await _mount(t);
    final first = b.sockets.single;
    first.frames.add(const CoreError('load failed'));
    await t.pump();
    await t.pump();
    expect(_composer(t).sendEnabled, isFalse);
    expect(find.text('Could not load this conversation.'), findsOneWidget);
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(b.sockets, hasLength(2));
    b.sockets.last.snapshot(const []);
    await t.pump();
    await t.pump();
    expect(_composer(t).sendEnabled, isTrue);
    expect(b.sockets.expand((s) => s.writes), isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('offline composer keeps focus and edits without a banner, spinner or send', (t) async {
    final b = await _mount(t);
    final first = b.sockets.single;
    first.snapshot(const [UserItem('inspect')], running: true);
    await t.pump();
    await t.pump();
    final focus = _composer(t).focusNode!..requestFocus();
    b.handshake = Completer<void>();
    await t.pump();
    first.frames.add(const CoreError(ChatConnection.disconnected));
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    expect(find.descendant(of: find.byType(TRChatComposer), matching: find.byType(TRSpinner)), findsNothing);
    expect(focus.hasFocus, isTrue);
    expect(_composer(t).sendEnabled, isFalse);
    t.testTextInput.enterText('offline draft');
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump(const Duration(seconds: 6));
    await t.pump();
    expect(find.text('Offline · reconnecting'), findsNothing);
    expect(focus.hasFocus, isTrue);
    b.handshake!.complete();
    await t.pump();
    expect(_composer(t).controller!.text, 'offline draft');
    expect(_composer(t).sendEnabled, isFalse);
    b.sockets.last.snapshot(const [UserItem('inspect')]);
    await t.pump();
    await t.pump();
    expect(focus.hasFocus, isTrue);
    expect(_composer(t).controller!.text, 'offline draft');
    expect(_composer(t).sendEnabled, isTrue);
    expect(b.sockets.expand((s) => s.writes), isEmpty);
    expect(b.sockets.expand((s) => s.adds), isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('heartbeat does not extend open deadline; keep draft and ignore late snapshot', (t) async {
    final b = await _mount(t);
    final first = b.sockets.single;
    first.snapshot(const [UserItem('inspect')], running: true);
    await t.pump();
    await t.pump();
    _composer(t).controller!.text = 'draft';
    _resume(t);
    await t.pump();
    final slow = b.sockets.last;
    await t.pump(const Duration(seconds: 7));
    slow.onReceive!();
    expect(find.text('Syncing conversation…'), findsOneWidget);
    await t.pump(const Duration(seconds: 18));
    slow.snapshot(const []);
    await t.pump();
    expect(_composer(t).sendEnabled, isFalse);
    await t.pump(const Duration(seconds: 1));
    await t.pump();
    expect(b.sockets, hasLength(3));
    b.sockets.last.snapshot(const [UserItem('inspect'), AssistantItem('complete')]);
    await t.pump();
    await t.pump();
    expect(_composer(t).controller!.text, 'draft');
    expect(_composer(t).running, isFalse);
    expect(_composer(t).sendEnabled, isTrue);
    expect(b.sockets.expand((s) => s.writes), isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('activity completion repairs missing TurnDone, not a normal racing completion', (t) async {
    final b = await _mount(t);
    final socket = b.sockets.single;
    final activity = t.widget<ChatPage>(find.byType(ChatPage)).session.activity;
    socket.snapshot(const [UserItem('inspect')], running: true);
    await t.pump();
    activity.seed(const [ConversationActivity(id: 'demo', resultSeq: 1)]);
    socket.frames.add(const TurnDone(resultSeq: 1));
    await t.pump();
    await t.pump(const Duration(seconds: 3));
    expect(b.sockets, hasLength(1));
    _composer(t).onSend('second');
    await t.pump();
    activity.seed(const [ConversationActivity(id: 'demo', resultSeq: 2)]);
    await t.pump(const Duration(seconds: 3));
    await t.pump();
    expect(b.sockets, hasLength(2));
    expect(b.sockets.last.writes, isEmpty);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('silent stream probes once despite live heartbeats', (t) async {
    final b = await _mount(t);
    final first = b.sockets.single;
    first.snapshot(const [UserItem('inspect')], running: true);
    first.frames.add(const AssistantDelta('partial'));
    await t.pump();
    for (var i = 0; i < 4; i++) {
      await t.pump(const Duration(seconds: 9));
      b.sockets.last.onReceive!();
    }
    expect(b.sockets, hasLength(2));
    b.sockets.last.snapshot(const [UserItem('inspect'), AssistantItem('partial')], running: true);
    await t.pump();
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(seconds: 9));
      b.sockets.last.onReceive!();
    }
    expect(b.sockets, hasLength(2));
    await t.pumpWidget(const SizedBox.shrink());
  });

  // Active replies animate continuously.
  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
  }

  testWidgets('visible image survives streaming and a fresh snapshot after resume', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 844);
    addTearDown(tester.view.reset);
    final backend = await _mount(tester);
    List<TranscriptItem> snapshot() => [
      const UserItem('Show the weekly totals.'),
      AssistantAttachmentItem(ChatAttachment('chart', 'chart.png', 'image/png', 375, 160, 96)),
      const AssistantItem('Here are the totals.'),
    ];
    final socket = backend.sockets.single;
    socket.snapshot(snapshot(), running: true);
    await settle(tester);
    final tile = find.byType(FileThumbnail);
    final element = tester.element(tile);
    final source = tester.widget<FileThumbnail>(tile).source;
    socket.frames.add(const AssistantDelta(' Friday was the busiest day.'));
    await settle(tester);
    expect(tester.element(tile), same(element));
    _resume(tester);
    await tester.pump();
    await tester.pump();
    backend.sockets.last.snapshot(snapshot(), running: true);
    await tester.pump();
    await tester.pump();
    expect(tester.element(tile), same(element));
    expect(tester.widget<FileThumbnail>(tile).source, same(source));
  });

  Finder action(String label) => find.byWidgetPredicate((w) => w is TRIconButton && w.label == label);

  for (final width in [390.0, 1280.0]) {
    testWidgets('queue actions follow compact desktop and full touch sizing at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 844);
      addTearDown(tester.view.reset);
      debugDefaultTargetPlatformOverride = width == 390 ? TargetPlatform.android : TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final socket = (await _mount(tester, adaptive: true)).sockets.single;
      socket.snapshot(const [UserItem('initial')], running: false);
      socket.frames.add(
        const QueueChanged(1, false, [QueuedMessage('1', 'short'), QueuedMessage('2', 'two')]),
      );
      await settle(tester);
      await tester.tap(_queuePill);
      await tester.pumpAndSettle();
      final handle = find.byType(ReorderableDragStartListener).first;
      final row = find.byKey(const ValueKey('1'));
      final deleteButton = find.descendant(of: row, matching: action('Delete 1'));
      final pause = action('Pause queue');
      final actionHeight = width == 390 ? 48.0 : 32.0;
      expect(tester.getSize(_queuePill).height, width == 390 ? 48.0 : 32.0);
      expect(tester.getSize(pause), Size.square(actionHeight));
      expect(tester.getSize(deleteButton), Size.square(actionHeight));
      final grip = tester.getRect(handle);
      final bounds = tester.getRect(row);
      expect(grip.width, actionHeight);
      expect(grip.height, bounds.height);
      expect(grip.left, bounds.left);
      expect(tester.getTopLeft(find.text('short')).dx, grip.right);
      await tester.tapAt(grip.bottomRight - const Offset(2, 2));
      await settle(tester);
      expect(socket.changes, isEmpty);
      expect(tester.getCenter(deleteButton).dy, closeTo(tester.getCenter(handle).dy, 1));
      expect(tester.getCenter(deleteButton).dy, closeTo(tester.getCenter(row).dy, 1));
      expect(find.ancestor(of: deleteButton, matching: find.byType(TRNavigationRow)), findsOneWidget);
      await tester.tap(deleteButton);
      await settle(tester);
      expect(socket.changes.single.action, QueueAction.remove);
      expect(socket.changes.single.id, '1');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  final drawer = find.byType(TRDrawer);
  final popover = find.byType(TRPopover);
  Finder inside(Finder parent, Finder child) => find.descendant(of: parent, matching: child);

  Finder deleteFor(Finder row) => inside(row, action('Delete 1'));

  Future<void> dismissDrawer(WidgetTester tester) async {
    Navigator.of(tester.element(drawer)).pop();
    await settle(tester);
    expect(drawer, findsNothing);
  }

  final goalPill = find.byKey(const ValueKey('goal-pill'));
  Goal goal(GoalStatus status, {String? reason}) =>
      Goal(objective: 'Verify release', status: status, continuations: 2, createdAt: 1, reason: reason);

  testWidgets('goal layer shares the dock with queue on mobile and controls the running goal', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 680);
    addTearDown(tester.view.reset);
    final socket = (await _mount(tester, adaptive: true)).sockets.single;
    socket.snapshot(const [UserItem('before')], goal: goal(GoalStatus.active), running: true);
    socket.frames.add(const QueueChanged(1, false, [QueuedMessage('q', 'Later')]));
    await settle(tester);
    expect(find.bySemanticsLabel('Goal · Active'), findsOneWidget);
    expect(tester.getRect(goalPill).left, tester.getRect(_queuePill).right + QueuePanel.gap);
    expect(tester.getRect(goalPill).bottom, lessThan(tester.getRect(find.byType(TRChatComposer)).top));
    await tester.tap(_queuePill);
    await settle(tester);
    expect(inside(drawer, find.text('Later')), findsOneWidget);
    _composer(tester).onSend('/goal');
    await tester.pump();
    await settle(tester);
    expect(socket.writes, isEmpty);
    expect(find.text('Later'), findsNothing);
    expect(inside(drawer, find.text('Automatic follow-ups: 2')), findsOneWidget);
    await tester.tap(find.text('Pause'));
    expect(socket.writes, ['goal:pause']);
    socket.frames.add(GoalChanged(goal(GoalStatus.paused, reason: 'Waiting')));
    socket.frames.add(const TurnDone());
    socket.frames.add(const QueueChanged(2, false, []));
    await settle(tester);
    expect(find.text('Waiting'), findsOneWidget);
    _composer(tester).controller!.text = 'keep draft';
    await tester.tap(find.text('Resume'));
    expect(socket.writes.last, 'goal:resume');
    socket.frames.add(GoalChanged(goal(GoalStatus.completed)));
    socket.frames.add(const TurnDone());
    await settle(tester);
    expect(_composer(tester).controller!.text, 'keep draft');
    expect(find.text('Resume'), findsNothing);
    expect(find.text('Goal · Completed'), findsOneWidget);
    await tester.tap(find.text('Clear goal'));
    expect(socket.writes.last, 'goal:clear');
    socket.frames.add(const GoalChanged(null));
    await settle(tester);
    expect(goalPill, findsNothing);
    expect(socket.adds, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  }, tags: 'chat_goal');

  for (final status in GoalStatus.values) {
    testWidgets('starting another goal when $status', (tester) async {
      final socket = (await _mount(tester)).sockets.single;
      final current = goal(status);
      socket.snapshot(const [UserItem('before')], goal: current);
      await settle(tester);
      const command = '/goal Check shortcuts';
      if (status == GoalStatus.completed) {
        expect(find.bySemanticsLabel('Goal achieved'), findsOneWidget);
        expect(inside(goalPill, find.text('Goal')), findsOneWidget);
        expect(inside(goalPill, find.byIcon(LucideIcons.check)), findsOneWidget);
        await tester.tap(goalPill);
        await settle(tester);
        expect(find.text('Goal · Completed'), findsOneWidget);
        await tester.tap(goalPill);
        await settle(tester);
      }
      _composer(tester).onSend(command);
      await settle(tester);
      if (status != GoalStatus.completed) {
        expect(socket.writes, isEmpty);
        expect(find.text('Replace current goal?'), findsOneWidget);
        expect(find.textContaining('Verify release'), findsOneWidget);
        await tester.tap(inside(find.byType(TRAlertDialog), find.text('Cancel')));
        await settle(tester);
        expect(_composer(tester).controller!.text, command);
        expect(socket.writes, isEmpty);
        _composer(tester).controller!.clear();
        _composer(tester).onSend(command);
        await settle(tester);
        await tester.tap(find.text('Replace'));
        await settle(tester);
      }
      expect(socket.writes, ['goal:Check shortcuts']);
      expect(socket.replacement, status == GoalStatus.completed ? isNull : same(current));
      expect(_composer(tester).controller!.text, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    }, tags: 'chat_goal');
  }

  testWidgets('a goal change during confirmation keeps the command without replacing anything', (
    tester,
  ) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('before')], goal: goal(GoalStatus.paused));
    await settle(tester);
    const command = '/goal Check shortcuts';
    _composer(tester).onSend(command);
    await settle(tester);
    socket.frames.add(GoalChanged(goal(GoalStatus.completed)));
    await settle(tester);
    await tester.tap(find.text('Replace'));
    await settle(tester);
    expect(socket.writes, isEmpty);
    expect(_composer(tester).controller!.text, command);
    await tester.pumpWidget(const SizedBox.shrink());
  }, tags: 'chat_goal');

  testWidgets('goal opens locally, starts once and reconnect replaces state without replay', (tester) async {
    final backend = await _mount(tester);
    final socket = backend.sockets.single;
    socket.snapshot(const [UserItem('before')]);
    await settle(tester);
    _composer(tester).onSend('/goal');
    await settle(tester);
    expect(find.textContaining('Start a goal with /goal'), findsOneWidget);
    expect(socket.writes, isEmpty);
    await tester.tap(goalPill);
    await settle(tester);
    _composer(tester).onSend('/goal Verify release');
    socket.frames.add(GoalChanged(goal(GoalStatus.active)));
    await settle(tester);
    expect(socket.writes, ['goal:Verify release']);
    _resume(tester);
    await tester.pump();
    await tester.pump();
    final second = backend.sockets.last;
    second.snapshot(const [
      UserItem('before'),
      UserItem('Verify release'),
    ], goal: goal(GoalStatus.blocked, reason: 'Missing input'));
    await settle(tester);
    await tester.tap(goalPill);
    await settle(tester);
    expect(find.text('Missing input'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);
    expect(second.writes, isEmpty);
    _composer(tester).onSend('/goal clear');
    expect(second.writes, ['goal:clear']);
    expect(_composer(tester).running, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  }, tags: 'chat_goal');
  for (final followUp in [false, true]) {
    for (final auth in ['token', 'oauth']) {
      testWidgets('chat input distinguishes MCP $auth and queued replies (followUp: $followUp)', (t) async {
        final socket = (await _mount(t, followUp: followUp)).sockets.single;
        socket.snapshot([
          const UserItem('Connect'),
          RequestItem(
            'connect',
            McpConnectRequest(server: 'docs', title: 'Docs', url: 'https://docs.test', auth: auth),
            const RequestPending(),
          ),
        ], running: true);
        await t.pump();
        await t.pump();
        expect(_composer(t).enabled, auth != 'token');
        final l = t.element(find.byType(TRChatComposer)).l10n;
        expect(
          _composer(t).placeholder,
          auth == 'token'
              ? l.chatUseTheSecureFormAbove
              : followUp
              ? l.chatQueueDuringRequest
              : l.chatSteerHint,
        );
        await t.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  for (final paged in [true, false]) {
    testWidgets('follow actual overflow, respect reading and resume at tail (pages: $paged)', (t) async {
      final backend = await _mount(t);
      final session = t.widget<ChatPage>(find.byType(ChatPage)).session;
      await session.setPageTurns(paged);
      final socket = backend.sockets.single;
      socket.snapshot([
        for (var i = 0; i < 10; i++) ...[UserItem('q$i'), AssistantItem('a$i')],
      ]);
      await t.pumpAndSettle();
      final scroll = t
          .widgetList<Scrollable>(find.byType(Scrollable))
          .map((w) => w.controller)
          .whereType<TranscriptController>()
          .single;
      _composer(t).onSend('test position');
      socket.frames
        ..add(const AssistantStart())
        ..add(const AssistantDelta('short'));
      Future<void> advance() async {
        for (var i = 0; i < 12; i++) {
          await t.pump(const Duration(milliseconds: 80));
        }
      }

      await advance();
      double y() => t.getTopLeft(find.text('test position')).dy;
      expect(y(), paged ? lessThan(150) : greaterThan(200));
      expect(scroll.mode, paged ? TranscriptScrollMode.anchored : TranscriptScrollMode.following);
      await session.setPageTurns(!paged);
      await advance();
      expect(y(), paged ? greaterThan(200) : lessThan(150));
      await session.setPageTurns(paged);
      await advance();
      socket.frames.add(AssistantDelta('\n\nLong paragraph.' * 40));
      await advance();
      expect(scroll.atTail, isTrue);
      expect(scroll.mode, TranscriptScrollMode.following);
      scroll.position.pointerScroll(-190);
      await t.pump();
      expect(scroll.follow(), isFalse);
      expect(scroll.mode, TranscriptScrollMode.detached);
      final reading = scroll.offset;
      socket.frames.add(const AssistantDelta('\n\nMore text.'));
      _composer(t).controller!.text = 'one\ntwo\nthree';
      await advance();
      expect(scroll.offset, closeTo(reading, 1));
      expect(scroll.follow(), isFalse);
      scroll.position.pointerScroll(10000);
      await t.pump();
      expect(scroll.follow(), isTrue);
      socket.frames.add(const AssistantDelta('\n\nFinal.'));
      await advance();
      expect(scroll.atTail, isTrue);
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final width in [390.0, 1280.0]) {
    testWidgets('dock and history agree on the first layout after a draft changes at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final socket = (await _mount(t)).sockets.single;
      socket.snapshot([
        for (var i = 0; i < 12; i++) ...[UserItem('old $i'), AssistantItem('reply $i')],
      ]);
      await t.pumpAndSettle();
      double gap() => t.getTopLeft(find.byType(TRChatComposer)).dy - t.getTopLeft(find.text('old 11')).dy;
      final initial = gap();
      _composer(t).controller!.text = 'one\ntwo\nthree\nfour';
      for (var i = 0; i < 20; i++) {
        await t.pump(const Duration(milliseconds: 16));
        expect(gap(), closeTo(initial, 1), reason: 'dock frame $i');
      }
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('send during a history fling follows the new page at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final socket = (await _mount(t)).sockets.single;
      socket.snapshot([
        for (var i = 0; i < 12; i++) ...[UserItem('old $i'), AssistantItem('reply $i')],
      ]);
      await t.pumpAndSettle();
      final viewport = find.byWidgetPredicate((w) => w is Scrollable && w.controller is TranscriptController);
      final scroll = t.widget<Scrollable>(viewport).controller! as TranscriptController;
      await t.fling(viewport, const Offset(0, 180), 1800);
      await t.pump(const Duration(milliseconds: 32));
      expect(scroll.mode, TranscriptScrollMode.detached);
      expect(scroll.position.isScrollingNotifier.value, isTrue);
      _composer(t).onSend('from history');
      socket.frames
        ..add(const AssistantStart())
        ..add(const AssistantDelta('short'))
        ..add(const TurnDone());
      await t.pump();
      await t.pump(const Duration(milliseconds: 80));
      await t.pumpAndSettle();
      expect(scroll.mode, TranscriptScrollMode.anchored);
      expect(scroll.atTail, isTrue);
      expect(t.getTopLeft(find.text('from history')).dy, lessThan(150));
      await t.pumpWidget(const SizedBox());
    });
    testWidgets('consecutive short pages glide without jumping at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final socket = (await _mount(t)).sockets.single;
      socket.snapshot([
        for (var i = 0; i < 12; i++) ...[UserItem('old $i'), AssistantItem('reply $i')],
      ]);
      await t.pumpAndSettle();
      _composer(t).onSend('first');
      socket.frames
        ..add(const AssistantStart())
        ..add(const AssistantDelta('small'))
        ..add(const TurnDone());
      await t.pumpAndSettle();
      double y(String s) => t.getTopLeft(find.text(s)).dy;
      final first = y('first');
      _composer(t).onSend('second');
      await t.pump();
      expect(y('first'), closeTo(first, 1));
      var last = y('second');
      final gap =
          t.getTopLeft(find.byType(TRChatUserBubble).last).dy -
          t.getBottomLeft(find.byType(TRChatResponse).last).dy;
      expect(gap, closeTo(ChatLayout.betweenTurnsGap, 0.5));
      final travel = last - first;
      expect(travel, greaterThan(50));
      for (var i = 0; i < 40; i++) {
        if (i == 3) {
          socket.frames
            ..add(const AssistantStart())
            ..add(const AssistantDelta('partial'));
        }
        await t.pump(const Duration(milliseconds: 16));
        final current = y('second');
        expect(last - current, inInclusiveRange(-0.5, travel * .25), reason: 'send frame $i');
        last = current;
      }
      expect(last, closeTo(first, 1));
      await t.pumpWidget(const SizedBox());
    });
    testWidgets('live page survives resize, editor growth, reconnect and completion at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final backend = await _mount(t);
      final first = backend.sockets.single;
      final history = [
        for (var i = 0; i < 9; i++) ...[UserItem('old $i'), AssistantItem('answer $i ' * 18)],
      ];
      first.snapshot(history);
      await t.pumpAndSettle();
      final dock = t.getRect(find.byType(TRChatComposer));
      final viewport = t.getRect(
        find.byWidgetPredicate((w) => w is Scrollable && w.controller is TranscriptController),
      );
      final column = viewport.width.clamp(0.0, TRChatTypography.columnWidth);
      expect(dock.center.dx, closeTo(viewport.center.dx, 1));
      expect(dock.width, lessThan(column - 2 * TRSpacing.extraLarge));
      expect(
        viewport.bottom - dock.bottom,
        TRAppShellBreakpoint.sm.isMobile(width) ? TRLayoutGap.pageInset : (column - dock.width) / 2,
      );
      _composer(t).onSend('current question');
      first.frames
        ..add(const AssistantStart())
        ..add(const AssistantDelta('partial'));
      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await t.pump(const Duration(milliseconds: 80));
        }
      }

      await settle();
      double y() => t.getTopLeft(find.text('current question')).dy;
      final top = y();
      expect(top, lessThan(160));
      _composer(t).controller!.text = 'one\ntwo\nthree';
      await settle();
      expect(y(), closeTo(top, 1));
      t.view.physicalSize = Size(width * .84, 844);
      for (var i = 0; i < 16; i++) {
        await t.pump(const Duration(milliseconds: 16));
        expect(y(), closeTo(top, 1), reason: 'width reflow frame $i');
      }
      t.view.physicalSize = Size(width * .93, 740);
      await settle();
      expect(y(), closeTo(top, 1));
      first.frames.add(const CoreError(ChatConnection.disconnected));
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      await t.pump();
      final second = backend.sockets.last;
      expect(second, isNot(same(first)));
      second.snapshot([
        ...history,
        const UserItem('current question'),
        const AssistantItem('partial'),
      ], running: true);
      await settle();
      expect(y(), closeTo(top, 1));
      second.frames.add(const TurnDone());
      await t.pumpAndSettle();
      expect(y(), closeTo(top, 1));
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('project chat keeps the model picker in the header and the editor adaptive', (t) async {
    final session = DemoSession('chat.activity', Routes.conversation('review'), AppStage.ready);
    final router = buildRouter(session);
    addTearDown(session.dispose);
    addTearDown(router.dispose);
    await t.pumpWidget(
      MaterialApp.router(
        routerConfig: router,
        theme: TinyrackTheme.dark(),
        localizationsDelegates: appDelegates,
      ),
    );
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    expect(session.conversations!.firstWhere((c) => c.id == 'review').project, 'workspace');
    expect(_composer(t).scope, isNull);
    expect(_composer(t).scopeIcon, isNull);
    expect(_composer(t).toolbar, isNull);
    expect(_composer(t).adaptive, isTrue);
    expect(find.descendant(of: find.byType(TRPaneHeader), matching: find.byType(ChatSetup)), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('prompt actions pack against the right edge through failure and resume at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final socket = (await _mount(t)).sockets.single;
      socket.snapshot(const []);
      await t.pumpAndSettle();
      _composer(t).onSend('inspect');
      final now = DateTime.now();
      socket.frames.add(TurnActivity(TurnPhase.preparing, null, now, now));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      final edit = action('Edit message');
      final copy = action('Copy message');
      final retry = action('Retry');
      final bubble = find.byType(TRChatUserBubble);
      final initialBubble = t.getRect(bubble);
      final initialCopy = t.getRect(copy);
      Rect glyph(Finder button) => t.getRect(find.descendant(of: button, matching: find.byType(Icon)).first);
      expect(glyph(copy).right, initialBubble.right);
      expect(initialCopy.right, greaterThan(initialBubble.right));
      expect(edit, findsNothing);
      expect(t.widget<TRIconButton>(copy).onPressed, isNotNull);
      socket.frames.add(const CoreError('503'));
      socket.frames.add(const TurnDone());
      await t.pumpAndSettle();
      expect(t.getRect(bubble), initialBubble);
      expect(t.getRect(edit), initialCopy);
      expect(glyph(edit).right, initialBubble.right);
      expect(t.getRect(copy).top, initialCopy.top);
      expect(t.getRect(copy).right, lessThanOrEqualTo(t.getRect(edit).left));
      expect(t.getRect(retry).right, lessThanOrEqualTo(t.getRect(copy).left));
      await t.tap(retry);
      await t.pump();
      expect(t.getRect(bubble), initialBubble);
      expect(t.getRect(copy), initialCopy);
      expect(retry, findsNothing);
      expect(socket.writes, ['send:inspect', 'command:resume']);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('a prompt followed by another prompt has no reply actions at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final socket = (await _mount(t)).sockets.single;
      socket.snapshot(const [
        UserItem('first'),
        AssistantItem('Done'),
        UserItem('second'),
        UserItem('third'),
        ToolItem('a', 'env_list', {}, ok: true),
      ], running: true);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      // Only the answered first turn can be branched while the last one runs.
      final branch = action('Branch from here');
      expect(branch, findsOneWidget);
      final first = t.getRect(find.text('first'));
      final second = t.getRect(find.text('second'));
      final third = t.getRect(find.text('third'));
      expect(t.getRect(branch).top, greaterThan(first.bottom));
      expect(t.getRect(branch).bottom, lessThanOrEqualTo(second.top));
      expect(third.top, greaterThan(second.bottom));
      socket.frames.add(const TurnDone());
      await t.pumpAndSettle();
      expect(action('Branch from here'), findsNWidgets(2));
      expect(action('Regenerate answer'), findsNWidgets(2));
      expect(action('Edit message'), findsNWidgets(3));
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('only completed turns show action rows at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final socket = (await _mount(t)).sockets.single;
      socket.snapshot(const [
        UserItem('', attachments: [ChatAttachment('a', 'notes.txt', 'text/plain', 12, null, null)]),
        ToolItem('b', 'env_list', {}, ok: true),
        UserItem('next'),
        // End with actual output so TurnDone does not insert an empty-answer notice.
        ToolItem('c', 'env_list', {}, ok: true),
      ], running: true);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      final next = find.byType(TRChatUserBubble);
      final reply = find.byType(ReplyActions).first;
      final before = t.getSize(next);
      expect(find.byType(ReplyActions), findsOneWidget);
      final height = t.getSize(reply).height;
      expect(height, greaterThan(0));
      expect(action('Copy message'), findsOneWidget);
      expect(action('Edit message'), findsNothing);
      expect(action('Branch from here'), findsOneWidget);
      expect(action('Regenerate answer'), findsNothing);
      socket.frames.add(const TurnDone());
      await t.pumpAndSettle();
      expect(action('Edit message'), findsNWidgets(2));
      expect(action('Branch from here'), findsWidgets);
      expect(action('Regenerate answer'), findsWidgets);
      expect(t.getSize(reply).height, height);
      expect(t.getSize(next), before);
      expect(find.byType(ReplyActions), findsNWidgets(2));
      await t.pumpWidget(const SizedBox());
    });
  }
  for (final (name, output, retry) in <(String, List<TranscriptItem>, bool)>[
    ('partial answer', const [AssistantItem('Checking')], false),
    ('tool only', const [ToolItem('a', 'env_list', {}, ok: true)], false),
    ('no output', const [AssistantItem('  '), ErrorItem('503')], true),
  ]) {
    testWidgets('restored failure with $name places retry on the correct side', (t) async {
      final socket = (await _mount(t)).sockets.single;
      socket.snapshot([
        const UserItem('previous'),
        const AssistantItem('Done'),
        const UserItem('inspect'),
        ...output,
        const ErrorItem('503'),
      ]);
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(action('Retry'), retry ? findsOneWidget : findsNothing);
      expect(action('Edit message'), findsWidgets);
      expect(action('Copy message'), findsWidgets);
      expect(action('Regenerate answer'), findsNWidgets(2));
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('rejected first send retries only the unchanged draft and never duplicates the bubble', (
    t,
  ) async {
    final socket = (await _mount(t)).sockets.single;
    socket.snapshot(const []);
    await t.pumpAndSettle();
    _composer(t).onSend('//help');
    await t.pump();
    socket.frames.add(const CoreError('rejected'));
    await t.pumpAndSettle();
    final controller = _composer(t).controller!;
    expect(controller.text, '//help');
    expect(find.byType(TRChatUserBubble), findsOneWidget);
    controller.text = 'different';
    await t.pump();
    expect(action('Retry'), findsNothing);
    controller.text = '//help';
    await t.pump();
    await t.tap(action('Retry'));
    await t.pump();
    expect(socket.writes, ['send:/help', 'send:/help']);
    expect(controller.text, isEmpty);
    expect(find.byType(TRChatUserBubble), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('Enter steers, Ctrl/Cmd Enter queue and rejection restores the draft without ending the run', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      final socket = (await _mount(tester)).sockets.single;
      socket.snapshot(const [UserItem('initial')], running: true);
      await tester.pump();
      await tester.pump();
      for (final modifier in [null, LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.metaLeft]) {
        final composer = _composer(tester);
        composer.focusNode!.requestFocus();
        composer.controller!.text = 'follow-up';
        await tester.pump();
        if (modifier != null) await tester.sendKeyDownEvent(modifier);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        if (modifier != null) await tester.sendKeyUpEvent(modifier);
        expect(socket.adds.last.steer, modifier == null);
        expect(composer.controller!.text, isEmpty);
        socket.frames.add(
          QueueAck(socket.adds.last.id, modifier == LogicalKeyboardKey.metaLeft ? 'Queue is full' : null),
        );
        await tester.pump();
        await tester.pump();
      }
      expect(socket.adds.map((m) => m.id).toSet(), hasLength(3));
      expect(_composer(tester).controller!.text, 'follow-up');
      // The reason stays next to the unsent text until that text changes.
      expect(find.byType(InlineError), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(find.byType(InlineError), findsOneWidget);
      _composer(tester).controller!.text = 'shorter';
      await tester.pump();
      expect(find.byType(InlineError), findsNothing);
      _composer(tester).onStop!();
      expect(socket.writes, ['stop']);
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('a running reply keeps short drafts inline until wrap', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('initial')], running: true);
    Future<void> settleInput() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(milliseconds: 500));
    }

    await settleInput();
    final composer = find.byType(TRChatComposer);
    final empty = tester.getRect(composer);
    final input = _composer(tester).controller!;
    input.text = '가';
    await settleInput();
    expect(tester.getRect(composer), empty);
    input.text = '가' * 100;
    await settleInput();
    expect(tester.getSize(composer).height, greaterThan(empty.height));
    input.text = '다시';
    await settleInput();
    expect(tester.getRect(composer), empty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('transcript extends behind the composer but keeps the last actions clear', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot([
      for (var i = 0; i < 10; i++) ...[UserItem('question $i'), AssistantItem('answer $i')],
    ]);
    await tester.pumpAndSettle();
    final viewport = find.byWidgetPredicate((w) => w is Scrollable && w.controller is TranscriptController);
    final composer = find.byType(TRChatComposer);
    final footer = find.byType(ReplyActions).last;
    final position = tester.widget<Scrollable>(viewport).controller!.position;
    expect(tester.getBottomLeft(viewport).dy, greaterThan(tester.getBottomLeft(composer).dy));
    expect(tester.getBottomLeft(footer).dy, lessThan(tester.getTopLeft(composer).dy));
    _composer(tester).controller!.text = 'one\ntwo\nthree';
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(footer).dy, lessThan(tester.getTopLeft(composer).dy));
    final tail = tester.getRect(footer);
    final extent = position.maxScrollExtent;
    const queued = [QueuedMessage('q', 'next')];
    for (final state in const [QueueChanged(1, true, queued), QueueChanged(2, false, [])]) {
      socket.frames.add(state);
      await tester.pumpAndSettle();
      expect(_queuePill, state.paused ? findsOneWidget : findsNothing);
      // The row reserves its own space instead of covering the last message.
      if (state.paused) {
        expect(tester.getRect(footer).bottom, lessThan(tester.getRect(find.byType(QueuePanel)).top));
      } else {
        expect(tester.getRect(footer), tail);
        expect(position.maxScrollExtent, extent);
      }
    }
    socket.frames.add(const QueueChanged(3, true, queued));
    await tester.pumpAndSettle();
    final top = tester.getTopLeft(footer).dy;
    final before = tester.getRect(composer);
    await tester.dragFrom(const Offset(390, 180), const Offset(0, 110));
    await tester.pumpAndSettle();
    expect(position.extentAfter, greaterThan(60));
    expect(tester.getTopLeft(footer).dy, greaterThan(top));
    expect(tester.getRect(composer), before);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('send menu only overrides one message at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 844);
      addTearDown(tester.view.reset);
      final socket = (await _mount(tester, adaptive: true)).sockets.single;
      socket.snapshot(const [UserItem('initial')], running: true);
      await settle(tester);
      final draft = _composer(tester).controller!;
      draft.text = 'change direction';
      await tester.pump();
      final send = action('Apply to current reply');
      await tester.longPress(send);
      await settle(tester);
      expect(socket.adds, isEmpty);
      expect(find.text('Interrupt and send'), findsOneWidget);
      await tester.tapAt(const Offset(8, 8));
      await settle(tester);
      expect(draft.text, 'change direction');
      expect(socket.adds, isEmpty);
      if (width > 600) {
        await tester.tap(send, buttons: 2, kind: PointerDeviceKind.mouse);
      } else {
        await tester.longPress(send);
      }
      await settle(tester);
      await tester.tap(find.text('Interrupt and send'));
      await settle(tester);
      expect(socket.writes, isNot(contains('stop')));
      expect(socket.adds.single.interrupt, isTrue);
      expect(socket.adds.single.steer, isFalse);
      expect(draft.text, isEmpty);
      socket.frames.add(QueueAck(socket.adds.single.id));
      await settle(tester);
      draft.text = 'next';
      await tester.pump();
      await tester.tap(send);
      expect(socket.adds.last.interrupt, isFalse);
      expect(socket.adds.last.steer, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('interrupt default sends a single command and respects paused queues', (tester) async {
    final backend = await _mount(tester);
    final socket = backend.sockets.single;
    socket.snapshot(const [UserItem('initial')], running: true);
    await settle(tester);
    (backend.resources['/api/settings/chat'] as Map)['defaultSendMode'] = 'interrupt';
    tester.widget<ChatPage>(find.byType(ChatPage)).session.queries.changed('chat_settings');
    await settle(tester);
    for (final paused in [false, true]) {
      if (paused) socket.frames.add(const QueueChanged(3, true, []));
      await settle(tester);
      _composer(tester).controller!.text = 'urgent';
      await tester.pump();
      await tester.tap(action(paused ? 'Add to queue' : 'Interrupt and send'));
      expect(socket.adds.last.interrupt, !paused);
      expect(socket.adds.last.steer, isFalse);
      socket.frames.add(QueueAck(socket.adds.last.id));
    }
    await settle(tester);
    expect(socket.adds, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('send button follows a live mode change, but never steers a paused queue', (tester) async {
    final backend = await _mount(tester);
    final socket = backend.sockets.single;
    socket.snapshot(const [UserItem('initial')], running: true);
    await settle(tester);
    final session = tester.widget<ChatPage>(find.byType(ChatPage)).session;
    Future<void> send(bool steer) async {
      final editor = _composer(tester);
      editor.controller!.text = 'new';
      await tester.pump();
      await tester.tap(action(steer ? 'Apply to current reply' : 'Add to queue'));
      expect(socket.adds.last.steer, steer);
      socket.frames.add(QueueAck(socket.adds.last.id));
      await settle(tester);
    }

    expect(_composer(tester).placeholder, 'Steer reply');
    await send(true);
    (backend.resources['/api/settings/chat'] as Map)['defaultSendMode'] = 'follow-up';
    session.queries.changed('chat_settings');
    await settle(tester);
    expect(_composer(tester).placeholder, 'Send after reply');
    await send(false);
    (backend.resources['/api/settings/chat'] as Map)['defaultSendMode'] = 'steer';
    session.queries.changed('chat_settings');
    socket.frames.add(const QueueChanged(3, true, []));
    await settle(tester);
    await send(false);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('one composer action switches between stop and send at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 844);
      addTearDown(tester.view.reset);
      final socket = (await _mount(tester, adaptive: true)).sockets.single;
      socket.snapshot(const [UserItem('initial')], running: true);
      await settle(tester);
      final draft = _composer(tester).controller!;
      final stop = action('Stop');
      final send = action('Apply to current reply');
      final bounds = tester.getRect(stop);
      for (final text in ['message', '', 'new draft', '   ']) {
        draft.text = text;
        await settle(tester);
        final typing = text.trim().isNotEmpty;
        expect(typing ? stop : send, findsNothing);
        expect(tester.getRect(typing ? send : stop), bounds);
        expect(_composer(tester).secondaryAction, isNull);
      }
      expect(socket.writes, isEmpty);
      expect(socket.adds, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('one send button queues a draft; applying a queued item is a named action', (tester) async {
    final socket = (await _mount(tester, followUp: true)).sockets.single;
    socket.snapshot(const [UserItem('initial')], running: true);
    await tester.pump();
    await tester.pump();
    final editor = _composer(tester);
    expect(editor.placeholder, 'Send after reply');
    editor.controller!.text = 'follow-up';
    await tester.pump();
    expect(action('Add to queue'), findsOneWidget);
    expect(action('Stop'), findsNothing);
    expect(action('Steer now'), findsNothing);
    await tester.tap(action('Add to queue'));
    expect(socket.adds.single.steer, isFalse);
    final message = socket.adds.single;
    socket.frames.add(QueueAck(message.id));
    socket.frames.add(QueueChanged(7, false, [message]));
    await tester.pump();
    await tester.pump();
    await tester.tap(_queuePill);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final row = inside(popover, find.byKey(ValueKey(message.id)));
    expect(inside(row, find.text('follow-up')), findsOneWidget);
    expect(inside(row, find.byType(TRMenu)), findsNothing);
    await tester.tap(inside(row, action('Apply to current reply 1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(socket.changes.single.toJson(), {
      'type': 'queue_change',
      'revision': 7,
      'action': 'steer',
      'id': message.id,
    });
    expect(socket.adds, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final save in [false, true]) {
    testWidgets('queued edit preserves the draft and waits for the server (save: $save)', (tester) async {
      final socket = (await _mount(tester)).sockets.single;
      socket.snapshot(const [UserItem('initial')], running: true);
      socket.frames.add(const QueueChanged(5, false, [QueuedMessage('q', 'Original')]));
      await tester.pump();
      await tester.pump();
      final draft = _composer(tester).controller!;
      draft.value = const TextEditingValue(text: 'Unsent', selection: TextSelection.collapsed(offset: 2));
      await tester.pump();
      await tester.tap(_queuePill);
      await settle(tester);
      await tester.tap(inside(popover, find.text('Original')));
      await tester.pump();
      expect(socket.changes.single.toJson(), {
        'type': 'queue_change',
        'revision': 5,
        'action': 'begin_edit',
        'id': 'q',
      });
      expect(action('Save'), findsNothing);
      expect(inside(popover, find.text('Original')), findsOneWidget);
      socket.frames.add(const QueueEditing('q'));
      await settle(tester);
      expect(find.byType(TRDialog), findsNothing);
      final edit = find.byType(TRChatComposer);
      expect(find.byType(QueuePanel), findsNothing);
      expect(_composer(tester).scope, 'Editing queued message · 1/1');
      expect(action('Stop'), findsNothing);
      expect(edit, findsOneWidget);
      expect(_composer(tester).controller, isNot(same(draft)));
      expect(draft.text, 'Unsent');
      final field = inside(edit, find.byType(EditableText));
      expect(tester.widget<EditableText>(field).controller.text, 'Original');
      await tester.enterText(field, 'Revised');
      await tester.pump();
      expect(inside(action('Cancel'), find.byIcon(LucideIcons.x)), findsOneWidget);
      expect(inside(action('Save'), find.byIcon(LucideIcons.save)), findsOneWidget);
      await tester.tap(inside(edit, action(save ? 'Save' : 'Cancel')));
      await tester.pump();
      expect(socket.changes.last.toJson(), {
        'type': 'queue_change',
        'revision': 5,
        'action': save ? 'edit' : 'cancel_edit',
        'id': 'q',
        if (save) 'text': 'Revised',
      });
      if (save) {
        expect(edit, findsOneWidget);
        socket.frames.add(const QueueChanged(6, false, [QueuedMessage('q', 'Revised')]));
        await tester.pump();
        await tester.pump();
      }
      await settle(tester);
      expect(action('Save'), findsNothing);
      expect(_composer(tester).controller, same(draft));
      expect(_queuePill, findsOneWidget);
      expect(_composer(tester).controller!.text, 'Unsent');
      expect(draft.selection.baseOffset, 2);
      expect(socket.adds, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('stopping waits for resume and the open queue switches back to pause', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('initial')], running: true);
    const messages = [QueuedMessage('queued', 'Follow up')];
    socket.frames.add(const QueueChanged(1, false, messages));
    await tester.pump();
    await tester.pump();
    final resume = inside(popover, find.text('Resume'));
    expect(resume, findsNothing);
    await tester.tap(action('Stop'));
    expect(socket.writes, ['stop']);
    socket.frames.add(const QueueChanged(2, true, messages));
    socket.frames.add(const TurnDone(stopped: true));
    await tester.pumpAndSettle();
    expect(socket.changes, isEmpty);
    expect(socket.adds, isEmpty);
    await tester.tap(_queuePill);
    await tester.pumpAndSettle();
    Finder buttonFor(Finder label) => find.ancestor(of: label, matching: find.byType(TRButton));
    final resumeButton = buttonFor(resume);
    final edge = tester.getRect(resumeButton).right;
    expect(tester.widget<TRButton>(resumeButton).appearance, TRAppearance.solid);
    await tester.tap(resume);
    expect(socket.changes.single.toJson(), {'type': 'queue_change', 'revision': 2, 'action': 'resume'});
    socket.frames.add(const QueueChanged(3, false, messages));
    await tester.pumpAndSettle();
    expect(resume, findsNothing);
    expect(inside(popover, find.text('Follow up')), findsOneWidget);
    final pauseButton = inside(popover, action('Pause queue'));
    expect(tester.widget<TRIconButton>(pauseButton).appearance, TRAppearance.ghost);
    expect(tester.getRect(pauseButton).right, closeTo(edge, .01));
    await tester.tap(pauseButton);
    expect(socket.changes.last.toJson(), {'type': 'queue_change', 'revision': 3, 'action': 'pause'});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reply activity merges batches, keeps turn boundaries and restores expansion', (t) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1000, 1000);
    addTearDown(t.view.reset);
    final socket = (await _mount(t)).sockets.single;
    SubagentItem run(String id, String status) => SubagentItem(
      SubagentRun.fromJson({
        'id': id,
        'batch': 'batch-$id',
        'status': status,
        'steps': 1,
        'started_at': 1,
        'finished_at': 2,
        'model': 'demo',
        'activity': [],
        'task': {'agent': 'review', 'title': 'Task $id', 'task': 'Check'},
      }),
    );
    List<TranscriptItem> history(String status) => [
      const UserItem('Earlier'),
      run('c', 'completed'),
      const UserItem('Review'),
      const ToolItem('before', 'read', {}, ok: true),
      const ToolItem('batch-a', 'subagent_spawn', {}, ok: true),
      run('a', 'completed'),
      const ToolItem('after', 'read', {}, ok: true),
      const AssistantItem('One more check'),
      const ToolItem('batch-b', 'subagent_run', {}, ok: true),
      run('b', status),
      const AssistantItem('Done'),
    ];
    socket.snapshot(history('failed'));
    await t.pumpAndSettle();
    final rows = find.byType(TRChatToolDisclosure);
    final group = find.byWidgetPredicate(
      (w) => w is TRChatToolDisclosure && w.label.startsWith('Tool calls:'),
    );
    TRChatToolDisclosure header() => t.widget<TRChatToolDisclosure>(group);
    // Only steps between the same messages share a line; lone agents stand alone.
    expect(rows, findsNWidgets(3));
    expect(find.byKey(const ValueKey('c')), findsOneWidget);
    expect(find.textContaining('One more check', findRichText: true), findsOneWidget);
    expect(header().label, 'Tool calls: 2 · agents 1/1');
    expect(header().status, TRChatToolStatus.succeeded);
    final lastAgent = find.descendant(of: find.byKey(const ValueKey('b')), matching: rows);
    expect(t.widget<TRChatToolDisclosure>(lastAgent).status, TRChatToolStatus.failed);
    await t.tap(group);
    await t.pumpAndSettle();
    final steps = [
      for (final id in ['before', 'a', 'after']) find.byKey(ValueKey(id)),
    ];
    for (final (i, step) in steps.indexed) {
      expect(step, findsOneWidget);
      if (i > 0) expect(t.getRect(step).top, t.getRect(steps[i - 1]).bottom);
    }
    socket.frames.add(Opened('demo', history('completed'), running: true, revision: 1));
    socket.frames.add(const TurnDone());
    await t.pump();
    await t.pumpAndSettle();
    expect(t.widget<TRChatToolDisclosure>(lastAgent).status, TRChatToolStatus.succeeded);
    expect(header().open, isTrue);
    expect(steps[1], findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('idle chat tracks active runs across batches independently of the queue', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 680);
    addTearDown(tester.view.reset);
    final socket = (await _mount(tester, adaptive: true)).sockets.single;
    // Active history rows have continuous progress animations.
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }

    SubagentRun run(String id, String status) => SubagentRun.fromJson({
      'id': id,
      'batch': 'batch-$id',
      'status': status,
      'steps': 1,
      'started_at': 1,
      'model': 'demo',
      'activity': [],
      'task': {'agent': 'review', 'title': 'Task $id ${'긴 작업 이름・長い名前 ' * 10}', 'task': 'Check'},
    });
    socket.snapshot([
      UserItem('earlier ' * 200),
      SubagentItem(run('a', 'queued')),
      SubagentItem(run('b', 'waiting_for_approval')),
      const AssistantItem('Done'),
    ]);
    socket.frames.add(const QueueChanged(1, false, [QueuedMessage('q', 'Next')]));
    await settle();
    final agents = find.byKey(const ValueKey('agents-pill'));
    final task = find.byKey(const ValueKey('a'));
    final message = find.byKey(const ValueKey('q'));
    expect(task, findsNothing);
    expect(message, findsNothing);
    expect(find.bySemanticsLabel('Subagents · 2 active · Waiting for approval'), findsOneWidget);
    expect(tester.getRect(_queuePill).right + QueuePanel.gap, tester.getRect(agents).left);
    expect(tester.getRect(agents).top, tester.getRect(_queuePill).top);
    final editor = tester.getRect(find.byType(TRChatComposer));
    final scroll = tester
        .widgetList<Scrollable>(find.byType(Scrollable))
        .map((w) => w.controller)
        .whereType<TranscriptController>()
        .single;
    final jump = find.byType(TRChatJumpButton);
    expect(scroll.atTail, isTrue);
    final reply = find.byType(ReplyActions).last;
    final tail = tester.getRect(reply);
    final extent = scroll.position.maxScrollExtent;
    expect(tail.bottom, lessThan(editor.top));
    await tester.tap(agents);
    await tester.pump();
    await tester.pump(TRMotion.normal ~/ 2);
    await tester.pump();
    expect(tester.getRect(reply), tail);
    await settle();
    expect(scroll.position.maxScrollExtent, extent);
    expect(tester.getRect(reply), tail);
    expect(inside(drawer, task).hitTestable(), findsOneWidget);
    final stop = inside(drawer, action('Stop all agents'));
    expect(stop.hitTestable(), findsOneWidget);
    expect(tester.getSize(stop), const Size.square(48));
    expect(scroll.atTail, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 380);
    await settle();
    expect(stop.hitTestable(), findsOneWidget);
    expect(tester.getBottomRight(stop).dy, lessThanOrEqualTo(300));
    final second = inside(drawer, find.byKey(const ValueKey('b')));
    await tester.ensureVisible(second);
    await settle();
    expect(second.hitTestable(), findsOneWidget);
    tester.view.resetViewInsets();
    await settle();
    await dismissDrawer(tester);
    expect(scroll.atTail, isTrue);
    expect(tester.getRect(reply), tail);
    await tester.tap(_queuePill);
    await settle();
    expect(inside(drawer, message).hitTestable(), findsOneWidget);
    expect(tester.getRect(reply), tail);
    expect(scroll.position.maxScrollExtent, extent);
    await dismissDrawer(tester);
    expect(tester.getRect(reply), tail);
    scroll.position.pointerScroll(-280);
    await settle();
    final before = scroll.offset;
    expect(tester.widget<TRChatJumpButton>(jump).visible, isTrue);
    final arrow = tester.getRect(find.descendant(of: jump, matching: find.byType(TRIconButton)));
    expect(arrow.center.dx, closeTo(editor.center.dx, 0.5));
    expect(arrow.bottom, lessThanOrEqualTo(tester.getTopLeft(find.byType(QueuePanel)).dy));
    expect(tester.getRect(find.byType(TRChatComposer)), editor);
    await tester.tap(_queuePill);
    await settle();
    expect(message.hitTestable(), findsOneWidget);
    expect(scroll.offset, before);
    expect(task, findsNothing);
    await dismissDrawer(tester);
    await tester.tap(jump);
    await tester.pump();
    await settle();
    expect(scroll.atTail, isTrue);
    socket.frames.add(SubagentEvent(run('a', 'completed')));
    await settle();
    expect(find.bySemanticsLabel('Subagents · 1 active · Waiting for approval'), findsOneWidget);
    await tester.tap(_queuePill);
    await settle();
    expect(message.hitTestable(), findsOneWidget);
    socket.frames.add(SubagentEvent(run('b', 'cancelled')));
    await settle();
    expect(agents, findsNothing);
    expect(message.hitTestable(), findsOneWidget);
    expect(find.text('Subagents · 2/2'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('phone keyboard leaves queue, editor and draft controls reachable', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 740);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    addTearDown(tester.view.resetViewInsets);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final socket = (await _mount(tester, adaptive: true)).sockets.single;
    socket.snapshot(const [UserItem('initial')], running: true);
    socket.frames.add(
      QueueChanged(1, false, List.generate(8, (i) => QueuedMessage('q$i', 'Queued text $i'))),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    final editor = find.byType(TRChatComposer);
    final origin = tester.getRect(editor);
    expect(origin.bottom, lessThanOrEqualTo(420));
    final panel = find.byType(QueuePanel);
    final input = _composer(tester).controller!;
    expect(_composer(tester).adaptive, isTrue);
    for (final text in ['First line\nSecond line', '']) {
      input.text = text;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));
      final field = tester.getRect(editor);
      final queue = tester.getRect(panel);
      expect(field.left, queue.left);
      expect(field.right, queue.right);
      expect(field.top - queue.bottom, QueuePanel.gap);
      expect(field.bottom, origin.bottom);
      if (text.isNotEmpty) expect(field.height, greaterThan(origin.height));
      expect(queue.top, isPositive);
    }
    await tester.tap(_queuePill);
    await settle(tester);
    expect(tester.getRect(editor), origin);
    await tester.tap(inside(drawer, find.text('Queued text 0')));
    await tester.pump();
    expect(socket.changes.single.action, QueueAction.beginEdit);
    socket.frames.add(const QueueEditing('q0'));
    await settle(tester);
    expect(drawer, findsNothing);
    final edit = find.byType(TRChatComposer);
    expect(_composer(tester).scope, 'Editing queued message · 1/8');
    expect(edit, findsOneWidget);
    // Back must not abandon a server-held edit.
    await Navigator.of(tester.element(edit)).maybePop();
    await settle(tester);
    expect(edit, findsOneWidget);
    expect(tester.getRect(editor).bottom, origin.bottom);
    final field = inside(edit, find.byType(EditableText));
    expect(field.hitTestable(), findsOneWidget);
    await tester.enterText(field, 'Changed on phone');
    await settle(tester);
    final cancelButton = inside(edit, action('Cancel'));
    final save = inside(edit, action('Save'));
    for (final control in [field, cancelButton, save]) {
      expect(control.hitTestable(), findsOneWidget);
      expect(tester.getBottomRight(control).dy, lessThanOrEqualTo(420));
    }
    await tester.tap(cancelButton);
    await settle(tester);
    expect(socket.changes.last.action, QueueAction.cancelEdit);
    expect(drawer, findsNothing);
    expect(_queuePill, findsOneWidget);
    expect(action('Save'), findsNothing);
    expect(tester.getRect(editor), origin);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (width, language) in [
    (390.0, 'ko'),
    (320.0, 'en'),
    (320.0, 'ja'),
    (720.0, 'ko'),
    (768.0, 'ko'),
  ]) {
    testWidgets('paused queue keeps resume and the first row accessible ($width, $language)', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 844);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          theme: TinyrackTheme.dark(),
          locale: Locale(language),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: appDelegates,
          home: Scaffold(
            body: TRUiDensityScope(
              density: width < 600 ? TRUiDensity.comfortable : TRUiDensity.standard,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: SizedBox(
                  width: width - 2 * TRSpacing.extraLarge,
                  child: QueuePanel(
                    queue: QueueChanged(3, true, [QueuedMessage('q', '변경 사항을 표로 정리해 줘・表にまとめて ' * 12)]),
                    running: false,
                    onChange: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final pill = tester.getRect(_queuePill);
      expect(pill.right, tester.getRect(find.byType(QueuePanel)).right);
      expect(pill.width, lessThan(width / 2));
      await tester.tap(_queuePill);
      await tester.pumpAndSettle();
      // Every adaptive panel changes form at the same width.
      final overlay = width < TRBreakpoints.compact ? drawer : popover;
      final list = inside(overlay, find.byType(ReorderableListView));
      expect(list, findsOneWidget);
      final l = tester.element(list).l10n;
      expect(inside(overlay, find.text('${l.chatQueueTitle} · 1')), findsOneWidget);
      final resume = inside(overlay, find.text(l.commonResume));
      final row = inside(list, find.byKey(const ValueKey('q')));
      expect(resume.hitTestable(), findsOneWidget);
      expect(tester.getBottomRight(resume).dy, lessThanOrEqualTo(tester.getTopLeft(row).dy));
      final deleteButton = inside(row, action('${l.commonDelete} 1'));
      expect(inside(row, find.byType(TRMenu)), findsNothing);
      expect(deleteButton.hitTestable(), findsOneWidget);
      expect(tester.getRect(_queuePill), pill);
      tester.view.viewInsets = const FakeViewPadding(bottom: 544);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(resume.hitTestable(), findsOneWidget);
      await tester.ensureVisible(deleteButton);
      await tester.pumpAndSettle();
      expect(deleteButton.hitTestable(), findsOneWidget);
      expect(tester.getBottomRight(deleteButton).dy, lessThanOrEqualTo(300));
    });
  }

  testWidgets('focused queue rows can move without dragging or opening an editor', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('initial')]);
    socket.frames.add(
      const QueueChanged(4, true, [QueuedMessage('a', 'First'), QueuedMessage('b', 'Second')]),
    );
    await tester.pumpAndSettle();
    await tester.tap(_queuePill);
    await tester.pumpAndSettle();
    Focus.of(tester.element(inside(popover, find.text('First')))).requestFocus();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();
    expect(socket.changes.single.toJson(), {
      'type': 'queue_change',
      'revision': 4,
      'action': 'move',
      'id': 'a',
      'index': 1,
    });
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('queue delete highlights only its own target and releases on exit', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('initial')]);
    socket.frames.add(
      const QueueChanged(4, true, [QueuedMessage('a', 'First'), QueuedMessage('b', 'Second')]),
    );
    await tester.pumpAndSettle();
    await tester.tap(_queuePill);
    await tester.pumpAndSettle();
    final row = inside(popover, find.byKey(const ValueKey('a')));
    final remove = deleteFor(row);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    for (final target in [row, remove, row]) {
      await mouse.moveTo(tester.getCenter(target));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TRIconButton>(remove).intent,
        target == remove ? TRIntent.danger : TRIntent.neutral,
      );
    }
    expect(socket.changes, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('only the dedicated handle reorders queued messages', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('initial')]);
    const first = QueuedMessage('first', 'First');
    const second = QueuedMessage('second', 'Second');
    socket.frames.add(const QueueChanged(4, true, [first, second]));
    await tester.pumpAndSettle();
    await tester.tap(_queuePill);
    await tester.pumpAndSettle();
    final row = inside(popover, find.byKey(const ValueKey('first')));
    final handle = inside(row, find.byType(ReorderableDragStartListener));
    final deleteButton = deleteFor(row);
    expect(handle.hitTestable(), findsOneWidget);
    expect(
      tester.widget<Icon>(inside(handle, find.byType(Icon))).semanticLabel,
      'Drag to reorder messages 1',
    );
    expect(deleteButton.hitTestable(), findsOneWidget);
    expect(inside(handle, find.byType(TRMenu)), findsNothing);
    expect(inside(handle, find.text('First')), findsNothing);
    final next = inside(popover, find.byKey(const ValueKey('second')));
    final distance = tester.getCenter(next).dy - tester.getCenter(row).dy;
    final initialSize = tester.getSize(row);
    final drag = await tester.startGesture(tester.getCenter(handle));
    for (var i = 0; i < 12; i++) {
      await drag.moveBy(Offset(0, (distance + 8) / 12));
      await tester.pump(const Duration(milliseconds: 32));
    }
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byKey(const ValueKey('first')).last), initialSize);
    expect(action('Delete 1').hitTestable(), findsNothing);
    await drag.up();
    await tester.pumpAndSettle();
    expect(socket.changes.single.toJson(), {
      'type': 'queue_change',
      'revision': 4,
      'action': 'move',
      'id': 'first',
      'index': 1,
    });
    expect(find.text('Delete'), findsNothing);
    socket.frames.add(const QueueChanged(5, true, [second, first]));
    await tester.pumpAndSettle();
    expect(tester.getCenter(next).dy, lessThan(tester.getCenter(row).dy));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('paused queue removes only the selected message directly', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('initial')], running: true);
    const first = QueuedMessage('first', 'First', steer: true);
    const second = QueuedMessage('second', 'Second', steer: true);
    socket.frames.add(const QueueChanged(2, true, [first, second]));
    await tester.pump();
    await tester.pump();
    final panel = find.byType(QueuePanel);
    final editor = tester.getRect(find.byType(TRChatComposer));
    expect(find.text('Resume'), findsNothing);
    await tester.tap(_queuePill);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    Finder inRow(String id, String label) => inside(find.byKey(ValueKey(id)), action(label));
    expect(inRow('second', 'Delete 2'), findsOneWidget);
    socket.frames.add(const QueueChanged(3, true, [second, first]));
    await settle(tester);
    expect(inRow('second', 'Delete 1'), findsOneWidget);
    expect(inRow('first', 'Delete 2'), findsOneWidget);
    for (final (revision, id) in [(3, 'second'), (4, 'first')]) {
      final row = inside(drawer, find.byKey(ValueKey(id)));
      expect(tester.getRect(find.byType(TRChatComposer)), editor);
      final remove = deleteFor(row);
      expect(tester.widget<TRIconButton>(remove).intent, TRIntent.neutral);
      expect(inside(remove, find.byIcon(LucideIcons.trash2)), findsOneWidget);
      expect(
        inside(row, find.byType(ReorderableDragStartListener)),
        revision == 3 ? findsOneWidget : findsNothing,
      );
      expect(socket.changes, hasLength(revision - 3));
      await tester.tap(remove);
      await settle(tester);
      expect(socket.changes.last.toJson(), {
        'type': 'queue_change',
        'revision': revision,
        'action': 'remove',
        'id': id,
      });
      socket.frames.add(QueueChanged(revision + 1, revision == 3, [if (revision == 3) first]));
      await settle(tester);
      expect(row, findsNothing);
    }
    expect(socket.changes, hasLength(2));
    expect(drawer, findsNothing);
    expect(panel, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('queue shares composer edges and keeps the same gap for 1, 6 and 30 messages', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('initial')], running: true);
    await tester.pump();
    await tester.pump();
    final composer = find.byType(TRChatComposer);
    final panel = find.byType(QueuePanel);
    final origin = tester.getTopLeft(composer);
    final entries = List.generate(30, (i) => QueuedMessage('$i', 'Message $i: ${'long ' * 30}'));
    for (final count in [1, 6, 30]) {
      socket.frames.add(QueueChanged(count, false, entries.take(count).toList()));
      await tester.pump();
      await tester.pump();
      expect(tester.getTopLeft(composer), origin);
      final bar = tester.getRect(panel);
      final input = tester.getRect(composer);
      expect(bar.left, input.left);
      expect(bar.right, input.right);
      expect(input.top - bar.bottom, TRSpacing.small);
      expect(find.bySemanticsLabel('Queued · $count'), findsOneWidget);
      expect(action('Pause queue'), findsNothing);
      expect(find.text('Resume'), findsNothing);
      final trigger = tester.getRect(_queuePill);
      expect(trigger.right, bar.right);
      expect(trigger.left, greaterThan(bar.center.dx));
      expect(trigger.height, bar.height);
      expect(find.byKey(const ValueKey('0')), findsNothing);
    }
    await tester.tap(_queuePill);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final list = inside(popover, find.byType(ReorderableListView));
    expect(list, findsOneWidget);
    final first = inside(list, find.byKey(const ValueKey('0')));
    final second = inside(list, find.byKey(const ValueKey('1')));
    expect(tester.getTopLeft(second).dy, tester.getBottomLeft(first).dy);
    expect(deleteFor(first).hitTestable(), findsOneWidget);
    expect(inside(first, find.byType(TRMenu)), findsNothing);
    final last = inside(list, find.byKey(const ValueKey('29')));
    expect(tester.getTopLeft(composer), origin);
    await tester.scrollUntilVisible(last, 240, scrollable: inside(list, find.byType(Scrollable)));
    await settle(tester);
    expect(last.hitTestable(), findsOneWidget);
    expect(tester.getBottomRight(last).dy, lessThanOrEqualTo(tester.getBottomRight(list).dy + 1));
    expect(tester.getTopLeft(composer).dy - tester.getBottomRight(panel).dy, QueuePanel.gap);
    await tester.tap(_queuePill);
    await settle(tester);
    expect(list, findsNothing);
    expect(tester.getTopLeft(composer), origin);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('reconnect settles a lost queue ack, stopped queues accept more, applied rows appear once', (
    tester,
  ) async {
    final backend = await _mount(tester);
    final first = backend.sockets.single;
    first.snapshot(const [UserItem('initial')], running: true);
    await tester.pump();
    await tester.pump();
    _composer(tester).onSend('follow-up');
    final message = first.adds.single;
    _resume(tester);
    await tester.pump();
    await tester.pump();
    final socket = backend.sockets.last;
    socket.snapshot(const [UserItem('initial')]);
    socket.frames.add(QueueChanged(5, true, [message]));
    await tester.pumpAndSettle();
    expect(_composer(tester).controller!.text, isEmpty);
    expect(socket.adds, isEmpty);
    expect(find.byType(QueuePanel), findsOneWidget);
    _composer(tester).onSend('more');
    expect(socket.adds.single.text, 'more');
    expect(socket.writes, isEmpty);
    expect(socket.changes, isEmpty);
    await tester.tap(_queuePill);
    await tester.pumpAndSettle();
    await tester.tap(inside(popover, find.text('Resume')));
    expect(socket.changes.single.toJson(), {'type': 'queue_change', 'revision': 5, 'action': 'resume'});
    socket.frames.add(QueueAck(socket.adds.single.id));
    socket.frames.add(const QueueChanged(6, false, []));
    socket.frames.add(QueueApplied(message.id, const UserItem('follow-up'), false));
    socket.frames.add(const TurnDone());
    await tester.pumpAndSettle();
    expect(find.byType(QueuePanel), findsNothing);
    expect(find.text('follow-up'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  final progress = find.byWidgetPredicate(
    (w) => w is TRChatToolDisclosure && w.status == TRChatToolStatus.running,
  );
  final ring = find.descendant(of: find.byType(TRChatComposer), matching: find.byType(TRSpinner));
  final statusRow = find.byType(TRChatStatusRow);
  void expectPreparing(WidgetTester t) {
    expect(statusRow, findsOneWidget);
    final row = t.widget<TRChatStatusRow>(statusRow);
    expect(row.status, TRChatToolStatus.running);
    expect(row.statusLabel, isNotNull);
    expect(find.descendant(of: statusRow, matching: find.byType(TRSpinner)), findsOneWidget);
    expect(progress, findsNothing);
    expect(ring, findsOneWidget);
  }

  void expectRunningHeader() {
    expect(statusRow, findsNothing);
    expect(progress, findsOneWidget);
    expect(progress.evaluate().single, same(find.byType(TRChatToolDisclosure).evaluate().last));
    expect(find.descendant(of: progress, matching: find.byType(TRSpinner)), findsOneWidget);
    expect(ring, findsOneWidget);
  }

  for (final width in [390.0, 1024.0]) {
    for (final preparing in [false, true]) {
      final transition = preparing ? 'preparing to first tool' : 'review ↔ execution';
      for (final (prose, reading) in [(true, false), (false, false), (true, true)]) {
        testWidgets(
          '$transition keeps tool geometry and scroll at $width after prose=$prose reading=$reading',
          (t) async {
            t.view.devicePixelRatio = 1;
            t.view.physicalSize = Size(width, 740);
            addTearDown(t.view.reset);
            final socket = (await _mount(t, adaptive: true)).sockets.single;
            final now = DateTime.now();
            socket.snapshot(
              [
                for (var i = 0; i < 14; i++) ...[UserItem('Earlier $i'), AssistantItem('Previous $i')],
                const UserItem('Inspect'),
                if (prose) const AssistantItem('I will check the workspace.'),
                if (!preparing) const ToolItem('a', 'env_exec', {}),
              ],
              running: true,
              activity: preparing ? null : TurnActivity(TurnPhase.executing, 'env_exec', now, now),
            );
            await t.pump();
            for (var i = 0; i < 12; i++) {
              await t.pump(const Duration(milliseconds: 80));
            }
            final pos = t
                .widgetList<Scrollable>(find.byType(Scrollable))
                .map((w) => w.controller)
                .whereType<TranscriptController>()
                .single
                .position;
            expect(pos.extentBefore, greaterThan(0));
            expect(pos.extentAfter, 0);
            if (reading) {
              pos.pointerScroll(-40);
              await t.pump();
              expect(pos.extentAfter, 40);
            }
            final anchor = prose ? find.byType(StreamingReply).last : find.byType(TRChatUserBubble).last;
            final stop = t.element(ring);
            // Measure every frame, before follow corrections can mask a jump.
            Object geometry() {
              expect(t.element(ring), same(stop));
              final waiting = preparing && statusRow.evaluate().isNotEmpty;
              final activity = waiting ? statusRow : progress;
              Finder inside(Finder target) => find.descendant(of: activity, matching: target);
              if (waiting) {
                expectPreparing(t);
                expect(find.byType(TRChatToolDisclosure), findsNothing);
              } else {
                expectRunningHeader();
                expect(find.byType(TRChatToolDisclosure), findsOneWidget);
              }
              final current = waiting
                  ? t.widget<TRChatStatusRow>(activity).label
                  : t.widget<TRChatToolDisclosure>(activity).label;

              return (
                extent: pos.maxScrollExtent,
                offset: pos.pixels,
                anchor: t.getTopLeft(anchor),
                activity: t.getRect(activity),
                composer: t.getRect(find.byType(TRChatComposer)),
                leading: t.getCenter(inside(find.byType(TRSpinner))),
                label: t.getTopLeft(inside(find.text(current))),
              );
            }

            if (preparing) expectPreparing(t);
            final before = geometry();
            for (final event in [
              if (preparing) const ToolCallEvent('a', 'env_exec', {}),
              const ToolResultEvent('a', true, 'ok'),
              TurnActivity(TurnPhase.reviewing, 'env_exec', now, now),
              const ToolCallEvent('b', 'env_exec', {}),
              TurnActivity(TurnPhase.executing, 'env_exec', now, now),
              const ToolResultEvent('b', true, 'ok'),
              TurnActivity(TurnPhase.reviewing, 'env_exec', now, now),
            ]) {
              socket.frames.add(event);
              // Sample every vsync, including event delivery and the follow animation.
              for (var frame = 0; frame < 30; frame++) {
                final ms = frame == 0 ? 0 : 16;
                await t.pump(Duration(milliseconds: ms));
                expect(geometry(), before, reason: '${event.runtimeType} frame $frame');
              }
              expectRunningHeader();
            }
            await t.pumpWidget(const SizedBox.shrink());
          },
        );
      }
    }
  }

  testWidgets('reasoning uses its own running header', (t) async {
    final socket = (await _mount(t)).sockets.single;
    final now = DateTime.now();
    socket.snapshot(
      const [UserItem('inspect'), SummaryItem('s', 'Checking options')],
      running: true,
      activity: TurnActivity(TurnPhase.reasoning, null, now, now),
    );
    await t.pump();
    await t.pump();
    expectRunningHeader();
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('pending approval has no separate progress row', (t) async {
    final socket = (await _mount(t)).sockets.single;
    socket.snapshot(const [
      UserItem('inspect'),
      RequestItem(
        'r',
        ApprovalRequest(tool: 'env_exec', arguments: {}, summary: 'Inspect'),
        RequestPending(),
      ),
    ], running: true);
    await t.pump();
    await t.pump();
    expect(find.byType(RequestCard), findsOneWidget);
    expect(statusRow, findsNothing);
    expect(ring, findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('send keeps one progress indicator across tools, prose and a failed call', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('previous'), ToolItem('old', 'env_exec', {}, ok: true)]);
    await tester.pumpAndSettle();
    _composer(tester).onSend('inspect');
    await tester.pump();
    expectPreparing(tester);
    await tester.pump(const Duration(seconds: 10));
    expectPreparing(tester);

    final now = DateTime.now();
    for (final event in [
      TurnActivity(TurnPhase.reasoning, null, now, now),
      const ToolCallEvent('a', 'env_exec', {}),
      const ToolResultEvent('a', true, 'ok'),
      const AssistantStart(),
      const AssistantDelta('checking'),
      const ToolCallEvent('b', 'env_exec', {}),
      const ToolResultEvent('b', false, 'failed'),
      const AssistantDelta('done'),
    ]) {
      socket.frames.add(event);
      await tester.pump();
      await tester.pump();
      if (event is TurnActivity || event is AssistantDelta) {
        expectPreparing(tester);
      } else if (event is ToolResultEvent && !event.ok) {
        final failed = tester.widget<TRChatToolDisclosure>(find.byType(TRChatToolDisclosure).last);
        expect(failed.status, TRChatToolStatus.failed);
        expect(failed.secondaryLabel, isNotEmpty);
        expect(statusRow, findsNothing);
        expect(ring, findsOneWidget);
      } else {
        expectRunningHeader();
      }
    }
    socket.frames.add(const TurnDone());
    await tester.pumpAndSettle();
    expect(statusRow, findsNothing);
    expect(progress, findsNothing);
    expect(ring, findsNothing);
  });

  testWidgets('a running tool shows its own elapsed time, not the turn age', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    final now = DateTime.now();
    // The turn started hours ago and waited for the user before this call.
    final turnStart = now.subtract(const Duration(hours: 9, minutes: 31));
    socket.snapshot(
      [
        const UserItem('inspect'),
        ToolItem('a', 'env_exec', const {}, startedAt: now.subtract(const Duration(minutes: 11, seconds: 5))),
      ],
      running: true,
      activity: TurnActivity(TurnPhase.executing, 'env_exec', turnStart, now),
    );
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('571m'), findsNothing);
    final call = tester.widget<TRChatToolDisclosure>(find.byType(TRChatToolDisclosure));
    expect(call.label, 'Run command');
    expect(call.statusLabel, 'Running');
    expect(call.secondaryLabel, contains('11m 5s'));
    expect(find.textContaining('11m 5s'), findsOneWidget);

    // A live call is timed from its event even when an older server omits the start.
    socket.frames.add(const ToolResultEvent('a', true, 'ok'));
    socket.frames.add(const ToolCallEvent('b', 'env_exec', {}));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('571m'), findsNothing);
    expect(find.textContaining('11m'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('restored prompt keeps preparing before and during streaming until stop', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('inspect')], running: true);
    await tester.pump();
    await tester.pump();
    expectPreparing(tester);
    socket.frames.add(const AssistantDelta('partial'));
    await tester.pump();
    await tester.pump();
    expectPreparing(tester);
    socket.frames.add(const TurnDone(stopped: true));
    await tester.pumpAndSettle();
    final notice = tester.widget<TRChatStatusRow>(statusRow);
    expect(notice.label, 'Stopped');
    expect(notice.status, TRChatToolStatus.denied);
    expect(progress, findsNothing);
    expect(ring, findsNothing);
  });

  testWidgets('closing tools at the tail hides jump and resumes following without a drag', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot([
      for (var i = 0; i < 10; i++) ...[UserItem('question $i'), AssistantItem('previous $i')],
      const UserItem('inspect'),
      for (var i = 0; i < 6; i++) ToolItem('$i', 'env_list_dir', {}, ok: true),
    ], running: true);
    Future<void> settle() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    await settle();
    final scroll = tester
        .widgetList<Scrollable>(find.byType(Scrollable))
        .map((w) => w.controller)
        .whereType<TranscriptController>()
        .single;
    bool visible() => tester.widget<TRChatJumpButton>(find.byType(TRChatJumpButton)).visible;
    final header = tester.getCenter(find.byType(TRChatToolDisclosure));
    expect(visible(), isFalse);
    await tester.tapAt(header);
    await settle();
    expect(scroll.position.extentAfter, greaterThan(1));
    expect(visible(), isTrue);
    await tester.tapAt(header);
    await settle();
    expect(scroll.position.extentAfter, 0);
    expect(visible(), isFalse);
    expect(scroll.follow(), isTrue);

    // Reading a little further up should survive the same toggle.
    scroll.position.pointerScroll(-40);
    await settle();
    final offset = scroll.offset;
    final shifted = tester.getTopLeft(find.byType(TRChatToolDisclosure)) + const Offset(16, 16);
    for (var i = 0; i < 2; i++) {
      await tester.tapAt(shifted);
      await settle();
      expect(tester.widget<TRChatToolDisclosure>(find.byType(TRChatToolDisclosure).first).open, i == 0);
      expect(scroll.offset, offset);
      expect(visible(), isTrue);
      expect(scroll.follow(), isFalse);
    }
    scroll.position.pointerScroll(40);
    await settle();
    expect(visible(), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('stream refresh preserves tool choices but updates results', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    final socket = (await _mount(tester)).sockets.single;
    const calls = [UserItem('inspect'), ToolItem('a', 'env_exec', {}), ToolItem('b', 'env_exec', {})];
    socket.snapshot(calls, running: true);
    Future<void> frame() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    await frame();
    final rows = find.byType(TRChatToolDisclosure);
    await tester.tap(rows.first);
    await frame();
    List<bool?> choices() => tester.widgetList<TRChatToolDisclosure>(rows).map((row) => row.open).toList();
    expect(choices(), [true, false, false]);
    await tester.tap(rows.at(1));
    await frame();
    expect(choices(), [true, true, false]);
    socket.frames.add(
      const Opened(
        'demo',
        [
          UserItem('inspect'),
          ToolItem('a', 'env_exec', {}, ok: true, output: 'updated result'),
          ToolItem('b', 'env_exec', {}, ok: true),
        ],
        running: true,
        revision: 1,
      ),
    );
    await frame();
    expect(choices(), [true, true, false]);
    expect(tester.widgetList<TRChatToolDisclosure>(rows).map((row) => row.status), [
      TRChatToolStatus.running,
      TRChatToolStatus.succeeded,
      TRChatToolStatus.succeeded,
    ]);
    socket.frames.add(const AssistantDelta('All done'));
    await frame();
    expect(choices(), [true, true, false]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('an expanded single tool stays expanded when the reply starts', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('inspect'), ToolItem('a', 'env_exec', {})], running: true);
    await tester.pump();
    await tester.pump();
    final rows = find.byType(TRChatToolDisclosure);
    await tester.tap(rows);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.widget<TRChatToolDisclosure>(rows).open, isTrue);
    socket.frames.add(const ToolResultEvent('a', true, 'ok'));
    socket.frames.add(const AssistantDelta('All done'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.widget<TRChatToolDisclosure>(rows).open, isTrue);
    expect(tester.widget<TRChatToolDisclosure>(rows).status, TRChatToolStatus.succeeded);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a wide tool toggles inline and retains input and output across the reply', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [
      UserItem('inspect'),
      ToolItem('a', 'env_list_dir', {'path': 'docs/guide'}),
    ], running: true);
    Future<void> frame() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    await frame();
    final rows = find.byType(TRChatToolDisclosure);
    expect(rows, findsOneWidget);
    await tester.tap(rows);
    await frame();
    final details = inside(rows, find.byType(ActionDetails));
    final input = inside(details, find.text('docs/guide', findRichText: true)).hitTestable();
    final output = inside(details, find.text('directory listing', findRichText: true)).hitTestable();
    expect(input, findsOneWidget);
    expect(output, findsNothing);
    socket.frames.add(const ToolResultEvent('a', true, 'directory listing'));
    await frame();
    expect(input, findsOneWidget);
    expect(output, findsOneWidget);
    socket.frames.add(const AssistantDelta('Done'));
    await frame();
    expect(input, findsOneWidget);
    expect(output, findsOneWidget);
    expect(tester.widget<TRChatToolDisclosure>(rows).open, isTrue);
    await tester.tapAt(tester.getTopLeft(rows) + const Offset(16, 16));
    await frame();
    expect(tester.widget<TRChatToolDisclosure>(rows).open, isFalse);
    expect(input, findsNothing);
    expect(output, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a wide tool expands a long result without nested vertical scrolling', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    final socket = (await _mount(tester)).sockets.single;
    final output = List.generate(120, (i) => 'entry-$i').join('\n');
    socket.snapshot([
      const UserItem('inspect'),
      ToolItem('a', 'env_list_dir', {'path': 'docs/guide'}, ok: true, output: output),
    ], running: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final row = find.byType(TRChatToolDisclosure);
    await tester.tap(row);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();

    final details = inside(row, find.byType(ActionDetails));
    expect(inside(details, find.text(output, findRichText: true)), findsOneWidget);
    expect(tester.getSize(row).height, greaterThan(tester.view.physicalSize.height));
    for (final state in tester.stateList<ScrollableState>(inside(row, find.byType(Scrollable)))) {
      if (state.position.axis == Axis.vertical) {
        expect(state.position.maxScrollExtent, state.position.minScrollExtent);
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('finished group names only what the user stopped and keeps individual outcomes', (t) async {
    final socket = (await _mount(t)).sockets.single;
    socket.snapshot(const [
      UserItem('inspect'),
      ToolItem('a', 'read', {}, ok: false, output: 'Missing'),
      ToolItem('b', 'read', {}, ok: false, output: 'The user denied access'),
      ToolItem('c', 'read', {}, ok: false, output: 'Cancelled by the user.'),
      ToolItem('d', 'read', {}, ok: true),
      AssistantItem('Done'),
    ]);
    await t.pumpAndSettle();
    final rows = find.byType(TRChatToolDisclosure);
    final group = t.widget<TRChatToolDisclosure>(rows);
    expect(group.label, 'Tool calls: 4');
    expect(group.status, TRChatToolStatus.succeeded);
    expect(group.issueLabel, isNot(contains('failed')));
    expect(group.issueLabel, contains('1 denied'));
    expect(group.issueLabel, contains('1 cancelled'));
    await t.tap(rows);
    await t.pumpAndSettle();
    expect(t.widgetList<TRChatToolDisclosure>(rows).skip(1).map((row) => row.status), [
      TRChatToolStatus.failed,
      TRChatToolStatus.denied,
      TRChatToolStatus.denied,
      TRChatToolStatus.succeeded,
    ]);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('tool gaps keep the group running and preserve the stop ring', (tester) async {
    final backend = await _mount(tester);
    final socket = backend.sockets.single;
    socket.snapshot(const [
      UserItem('inspect'),
      ToolItem('a', 'env_list_dir', {}, ok: true),
      ToolItem('b', 'env_read_file', {}),
    ], running: true);
    Future<void> frame() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    await frame();
    final group = find.byType(TRChatToolDisclosure);

    final stop = tester.element(ring);
    final spinner = find.descendant(of: group, matching: find.byType(TRSpinner));
    for (final event in const [
      ToolResultEvent('b', true, 'ok'),
      ToolCallEvent('c', 'env_exec', {}),
      ToolResultEvent('c', true, 'ok'),
    ]) {
      socket.frames.add(event);
      await frame();
      expect(tester.widget<TRChatToolDisclosure>(group).status, TRChatToolStatus.running);
      expect(tester.element(ring), same(stop));
      expect(spinner, findsOneWidget);
      expect(find.byType(TRChatStatusRow), findsNothing);
    }
    socket.frames.add(const AssistantDelta('All done'));
    await frame();
    expect(tester.widget<TRChatToolDisclosure>(group).status, TRChatToolStatus.succeeded);
    expect(tester.widget<TRChatToolDisclosure>(group).label, 'Tool calls: 3');
    expect(tester.element(ring), same(stop));
    expect(spinner, findsNothing);
    expectPreparing(tester);
    socket.frames.add(const TurnDone());
    await frame();
    expect(statusRow, findsNothing);
    expect(ring, findsNothing);
    expect(spinner, findsNothing);
    expect(tester.widget<TRChatToolDisclosure>(group).status, TRChatToolStatus.succeeded);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('tool-only ending adds actions only when visible and follows the bottom', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot([
      for (var i = 0; i < 10; i++) ...[UserItem('question $i'), AssistantItem('previous $i')],
      const UserItem('inspect'),
      const AssistantItem('Checking'),
      const ToolItem('a', 'env_list_dir', {}, ok: true),
      const ToolItem('b', 'env_read_file', {}, ok: true),
    ], running: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    final scroll = tester
        .widgetList<Scrollable>(find.byType(Scrollable))
        .map((w) => w.controller)
        .whereType<TranscriptController>()
        .single;
    final extent = scroll.position.maxScrollExtent;
    expect(scroll.position.extentBefore, greaterThan(0));
    expect(scroll.position.extentAfter, 0);
    final group = find.byType(TRChatToolDisclosure);
    final rect = tester.getRect(group);
    expect(progress, findsOneWidget);
    expect(find.byKey(const ValueKey(10)), findsNothing);
    final fade = find.descendant(of: find.byType(ReplyActions).last, matching: find.byType(Opacity)).first;
    socket.frames.add(const TurnDone());
    await tester.pump();
    await tester.pump();
    await tester.pumpAndSettle();
    expect(progress, findsNothing);
    expect(tester.widget<Opacity>(fade).opacity, 1);
    expect(scroll.position.maxScrollExtent, greaterThan(extent));
    expect(scroll.position.extentAfter, 0);
    expect(tester.getRect(group).bottom, lessThan(rect.bottom));

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('sending glides from the previous position to the new turn', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final backend = await _mount(tester);
    backend.sockets.single.snapshot([
      for (var i = 0; i < 8; i++) ...[UserItem('question $i'), AssistantItem('answer $i')],
    ]);
    await tester.pumpAndSettle();
    final scroll = tester
        .widgetList<Scrollable>(find.byType(Scrollable))
        .map((widget) => widget.controller)
        .whereType<TranscriptController>()
        .single;
    final before = scroll.offset;
    _composer(tester).onSend('next');
    await tester.pump();
    final end = scroll.position.maxScrollExtent;
    expect(end, greaterThan(before));
    expect(scroll.offset, before);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(scroll.offset, inExclusiveRange(before, end));
    await tester.pump(const Duration(milliseconds: 500));
    expect(scroll.position.extentAfter, closeTo(0, 0.5));
    // No part of the previous response (including its action rail) is onstage.
    expect(find.byType(StreamingReply).hitTestable(at: Alignment.bottomCenter), findsNothing);
    expect(find.text('next'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('sending the next turn stops the previous answer fade immediately', (tester) async {
    final socket = (await _mount(tester)).sockets.single;
    socket.snapshot(const [UserItem('first')], running: true);
    await tester.pump();
    socket.frames.add(const AssistantStart());
    socket.frames.add(const AssistantDelta('previous answer'));
    await tester.pump();
    socket.frames.add(const TurnDone());
    await tester.pump();
    expect(find.byType(ReplyFade), findsOneWidget);
    _composer(tester).onSend('second');
    await tester.pump();
    expect(find.byType(ReplyFade), findsNothing);
    socket.frames.add(const AssistantStart());
    socket.frames.add(const AssistantDelta('next answer'));
    await tester.pump();
    final replies = tester.widgetList<StreamingReply>(find.byType(StreamingReply));
    expect(replies.map((r) => r.latest), [false, true]);
    expect(find.byType(ReplyFade), findsOneWidget);
    socket.frames.add(const TurnDone());
    await tester.pumpAndSettle();
  });

  for (final committed in [true, false]) {
    testWidgets('lost ack: reconcile repeated prompt with the new turn (committed: $committed)', (
      tester,
    ) async {
      final backend = await _mount(tester);
      final first = backend.sockets.single;
      const history = [UserItem('repeat'), AssistantItem('previous')];
      first.snapshot(history, turnStart: 40);
      await tester.pumpAndSettle();
      final composer = _composer(tester);
      composer.onSend('repeat');
      composer.onSend('repeat');
      composer.controller!.text = 'next draft';
      first.frames.add(const CoreError(ChatConnection.disconnected));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(backend.sockets, hasLength(2));
      final second = backend.sockets.last;
      expect(second.opens.single, greaterThan(first.opens.single));
      second.snapshot(const [UserItem('stale')], request: first.opens.single);
      second.frames.add(const AssistantDelta('late'));
      final now = DateTime.now();
      second.frames.add(TurnActivity(TurnPhase.preparing, null, now, now));
      await tester.pump();
      expect(_composer(tester).sendEnabled, isFalse);
      composer.onSend('stale send');
      // The reconnect window can shift by a turn even with the same visible prompt.
      second.snapshot(const [UserItem('repeat'), AssistantItem('latest')], turnStart: committed ? 41 : 40);
      await tester.pumpAndSettle();
      expect(_composer(tester).controller!.text, committed ? 'next draft' : 'repeat\nnext draft');
      expect(_composer(tester).sendEnabled, isTrue);
      expect(first.writes, ['send:repeat']);
      expect(second.writes, isEmpty);
      expect(find.text('stale'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('resume replaces the transcript, gates stale actions and never replays responses or stop', (
    tester,
  ) async {
    final backend = await _mount(tester);
    final first = backend.sockets.single;
    const request = RequestItem(
      'r',
      ChoiceRequest(question: 'Choose', options: ['A', 'B']),
      RequestPending(),
    );
    first.snapshot(const [UserItem('original'), request], running: true);
    await tester.pumpAndSettle();
    expect(_composer(tester).showStopProgress, isFalse);
    expect(statusRow, findsNothing);
    expect(progress, findsNothing);
    final responder = tester.widget<RequestCard>(find.byType(RequestCard)).responder;
    final stop = _composer(tester).onStop!;
    responder.choose('r', 0);
    responder.dismiss('r');
    stop();
    stop();
    expect(first.writes, ['choose:0', 'stop']);
    _resume(tester);
    await tester.pump();
    await tester.pump();
    final second = backend.sockets.last;
    expect(backend.sockets, hasLength(2));
    expect(second.opens.single, greaterThan(first.opens.single));
    stop();
    responder.choose('r', 1);
    expect(second.writes, isEmpty);
    second.snapshot(const [UserItem('restored'), request], running: true);
    await tester.pumpAndSettle();
    expect(find.text('original'), findsNothing);
    expect(find.text('restored'), findsOneWidget);
    expect(second.writes, isEmpty);
    responder.choose('r', 1);
    second.frames.add(const RequestUpdated('r', RequestChosen(1)));
    await tester.pump();
    await tester.pump();
    expectPreparing(tester);
    responder.dismiss('r');
    expect(second.writes, ['choose:1']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('resume after a command opens once and accepts the completed snapshot without retrying', (
    tester,
  ) async {
    final backend = await _mount(tester);
    final first = backend.sockets.single;
    first.snapshot(const [UserItem('before')]);
    await tester.pumpAndSettle();
    final composer = _composer(tester);
    composer.onSend('/compact');
    composer.onSend('/compact');
    _resume(tester);
    await tester.pump();
    await tester.pump();
    final second = backend.sockets.last;
    second.snapshot(const [UserItem('after')]);
    await tester.pumpAndSettle();
    expect(find.text('after'), findsOneWidget);
    expect(_composer(tester).running, isFalse);
    expect(first.writes, ['command:compact']);
    expect(second.writes, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
