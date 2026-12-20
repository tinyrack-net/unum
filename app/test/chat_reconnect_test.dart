import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/reply_fade.dart';
import 'package:unum_app/src/chat/request_card.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

class _Backend extends DemoBackend {
  _Backend() : super('chat.new', {});
  final sockets = <_Socket>[];

  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) {
    final socket = _Socket(config, onReceive);
    sockets.add(socket);
    return socket;
  }
}

class _Socket extends ChatConnection {
  _Socket(super.config, void Function()? receive) : super.transport(onReceive: receive);
  final frames = StreamController<CoreEvent>();
  final opens = <int>[];
  final writes = <String>[];

  @override
  Stream<CoreEvent> get events => frames.stream;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() => frames.close();
  @override
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) {
    expectSync(id, 'demo');
    opens.add(requestId);
  }

  void snapshot(List<TranscriptItem> items, {bool running = false, int? request, int turnStart = 0}) {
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
      ),
    );
  }

  @override
  void send(String text, {ModelSelection? selection, List<ChatAttachment> attachments = const []}) =>
      writes.add('send:$text');
  @override
  void execute(ChatCommand command, String instructions, ModelSelection? selection) =>
      writes.add('command:${command.name}');
  @override
  void choose(String request, int option) => writes.add('choose:$option');
  @override
  void dismiss(String request) => writes.add('dismiss');
  @override
  void stop() => writes.add('stop');
}

Future<_Backend> _mount(WidgetTester tester) async {
  final backend = _Backend();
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
