import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/result_visibility.dart';
import 'package:unum_app/src/chat/streaming_reply.dart';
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
  @override
  void send(String text, {ModelSelection? selection, List<ChatAttachment> attachments = const []}) {}
  late String? current;
  late int request;
  @override
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) {
    current = id;
    request = requestId;
  }

  void snapshot(List<TranscriptItem> items, {bool running = false, int? serial}) {
    frames.add(Opened(current, items, running: running, requestId: serial ?? request, revision: 1));
  }
}

class _Backend extends DemoBackend {
  _Backend() : super('chat.new', {});
  late final _Socket socket;
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => socket = _Socket(config);
}

Future<(_Socket, Future<void> Function(String))> _mount(WidgetTester t, {VoidCallback? afterFrame}) async {
  final backend = _Backend();
  final session = DemoSession('chat.new', Routes.conversation('demo'), AppStage.ready)
    ..config = CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend);
  final router = buildRouter(session);
  addTearDown(session.dispose);
  addTearDown(router.dispose);
  addTearDown(backend.client.close);
  addTearDown(backend.gate.dispose);
  await t.pumpWidget(
    MaterialApp.router(
      routerConfig: router,
      theme: TinyrackTheme.light(),
      localizationsDelegates: appDelegates,
    ),
  );
  await t.pump();
  await t.pump();
  Future<void> visit(String id) async {
    router.go(Routes.conversation(id));
    await t.pump();
    afterFrame?.call();
    await t.pump();
    afterFrame?.call();
    expect(backend.socket.current, id);
  }

  return (backend.socket, visit);
}

void main() {
  for (final accepted in [true, false]) {
    testWidgets('rapid round trip validates the pending turn (accepted: $accepted)', (t) async {
      final (socket, visit) = await _mount(t);
      final items = [
        for (var i = 0; i < 10; i++) ...[UserItem('q$i'), AssistantItem('a$i')],
      ];
      socket.snapshot(items);
      await t.pumpAndSettle();
      t.widget<TRChatComposer>(find.byType(TRChatComposer)).onSend('pending');
      await visit('other');
      final stale = socket.request;
      await visit('demo');
      socket.snapshot(const [UserItem('obsolete')], serial: stale);
      await t.pump();
      expect(find.text('obsolete'), findsNothing);
      final label = accepted ? 'pending' : 'different';
      socket.snapshot([...items, UserItem(label), const AssistantItem('answer')]);
      await t.pumpAndSettle();
      expect(t.getTopLeft(find.text(label)).dy, accepted ? lessThan(150) : greaterThan(200));
      await t.pumpWidget(const SizedBox());
    });
  }
  for (final width in [390.0, 1280.0]) {
    testWidgets('switch before acknowledgement restores the confirmed page at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final (socket, visit) = await _mount(t);
      final items = [
        for (var i = 0; i < 10; i++) ...[UserItem('old $i'), AssistantItem('answer $i')],
      ];
      socket.snapshot(items);
      await t.pumpAndSettle();
      t.widget<TRChatComposer>(find.byType(TRChatComposer)).onSend('in flight');
      await t.pump();
      await visit('other');
      socket.snapshot(const [UserItem('other'), AssistantItem('answer')]);
      await t.pumpAndSettle();
      await visit('demo');
      expect(find.text('in flight'), findsNothing);
      socket.snapshot([...items, const UserItem('in flight'), const AssistantItem('short')]);
      double? first;
      for (var i = 0; i < 25; i++) {
        await t.pump(const Duration(milliseconds: 16));
        final top = t.getTopLeft(find.text('in flight')).dy;
        first ??= top;
        expect(first, inInclusiveRange(60, 150));
        expect(top, closeTo(first, 1), reason: 'frame $i');
      }
      await t.pumpWidget(const SizedBox());
    });
    testWidgets('toggle during glide and revisit both modes at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final (socket, visit) = await _mount(t);
      final session = t.widget<ChatPage>(find.byType(ChatPage)).session;
      final items = [
        for (var i = 0; i < 10; i++) ...[UserItem('old $i'), AssistantItem('answer $i')],
      ];
      socket.snapshot(items);
      await t.pumpAndSettle();
      t.widget<TRChatComposer>(find.byType(TRChatComposer)).onSend('latest');
      socket.frames
        ..add(const AssistantStart())
        ..add(const AssistantDelta('short'))
        ..add(const TurnDone());
      await t.pump();
      await t.pump(const Duration(milliseconds: 280));
      double y() => t.getTopLeft(find.text('latest')).dy;
      for (final enabled in [false, true, false, true]) {
        await session.setPageTurns(enabled);
        await t.pump();
        final top = y();
        await t.pumpAndSettle();
        expect(y(), enabled ? lessThan(150) : greaterThan(300));
        expect(top, closeTo(y(), 1), reason: 'toggle $enabled');
        await visit('other');
        await visit('demo');
        expect(y(), closeTo(top, 1));
        socket.snapshot([...items, const UserItem('latest'), const AssistantItem('short')]);
        for (var i = 0; i < 20; i++) {
          await t.pump(const Duration(milliseconds: 16));
          expect(y(), closeTo(top, 1), reason: 'frame $i');
        }
      }
      await t.pumpWidget(const SizedBox());
    });
  }
  testWidgets('first visible frame uses the destination draft, not the outgoing dock', (t) async {
    double? expected;
    double top() => t.getTopLeft(find.text('old 11')).dy;
    final (socket, visit) = await _mount(
      t,
      afterFrame: () {
        if (expected != null && find.text('old 11').evaluate().isNotEmpty) {
          expect(top(), closeTo(expected, 1));
        }
      },
    );
    final items = [
      for (var i = 0; i < 12; i++) ...[UserItem('old $i'), AssistantItem('answer $i')],
    ];
    socket.snapshot(items);
    await t.pumpAndSettle();
    expected = top();
    await visit('other');
    socket.snapshot(const [UserItem('other'), AssistantItem('short')]);
    await t.pumpAndSettle();
    t.widget<TRChatComposer>(find.byType(TRChatComposer)).controller!.text = 'one\ntwo\nthree\nfour';
    await t.pumpAndSettle();
    await visit('demo');
    expect(top(), closeTo(expected, 1));
    socket.snapshot(items);
    for (var i = 0; i < 20; i++) {
      await t.pump(const Duration(milliseconds: 16));
      expect(top(), closeTo(expected, 1), reason: 'snapshot frame $i');
    }
    await t.pumpWidget(const SizedBox());
  });

  for (final preview in [true, false]) {
    testWidgets('sent page stays at the top on every frame of reentry (preview: $preview)', (t) async {
      final (socket, visit) = await _mount(t);
      final items = <TranscriptItem>[
        for (var i = 0; i < 10; i++) ...[UserItem('Q$i'), AssistantItem('A$i')],
        if (!preview) ToolItem('t', 'tool', {'large': 'x' * 300000}, ok: true),
      ];
      socket.snapshot(items);
      await t.pumpAndSettle();
      t.widget<TRChatComposer>(find.byType(TRChatComposer)).onSend('latest');
      socket.frames
        ..add(const AssistantStart())
        ..add(const AssistantDelta('short'))
        ..add(const TurnDone());
      await t.pumpAndSettle();
      items.addAll(const [UserItem('latest'), AssistantItem('short')]);
      double top(String text) => t.getTopLeft(find.text(text)).dy;
      final sent = top('latest');
      expect(sent, lessThan(150));
      await visit('other');
      final composer = t.getRect(find.byType(TRChatComposer));
      socket.snapshot([
        for (var i = 0; i < 10; i++) ...[UserItem('B$i'), AssistantItem('reply')],
      ]);
      await t.pump();
      final first = top('B9');
      expect(t.getRect(find.byType(TRChatComposer)), composer);
      await t.pumpAndSettle();
      expect(first, greaterThan(200));
      expect(top('B9'), closeTo(first, 1));
      await visit('demo');
      if (preview) {
        expect(top('latest'), closeTo(sent, 1));
      } else {
        expect(find.text('latest'), findsNothing);
      }
      socket.snapshot(items);
      for (var i = 0; i < 4; i++) {
        await t.pump(const Duration(milliseconds: 16));
        expect(top('latest'), closeTo(sent, 1));
      }
      await visit('other');
      await visit('demo');
      socket.snapshot([...items, const UserItem('later turn'), const AssistantItem('new reply')]);
      await t.pumpAndSettle();
      expect(top('later turn'), greaterThan(200));
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('warm route paints before open but only the current snapshot unlocks it', (t) async {
    final (socket, visit) = await _mount(t);
    final first = socket.request;
    socket.snapshot(const [UserItem('first'), AssistantItem('original')]);
    await t.pumpAndSettle();
    await visit('other');
    socket.snapshot(const [UserItem('other chat'), AssistantItem('other reply')]);
    await t.pumpAndSettle();
    await visit('demo');
    expect(find.text('first'), findsOneWidget);
    expect(find.text('other chat'), findsNothing);
    expect(find.byType(ResultVisibility), findsNothing);
    expect(t.widget<TRChatComposer>(find.byType(TRChatComposer)).sendEnabled, isFalse);
    socket.snapshot(const [UserItem('obsolete')], serial: first);
    socket.frames.add(const AssistantDelta('late'));
    await t.pump();
    await t.pump();
    String reply() => t.widget<StreamingReply>(find.byType(StreamingReply)).text;
    expect(reply(), 'original');
    socket.snapshot(const [UserItem('fresh'), AssistantItem('live')], running: true);
    socket.frames.add(const AssistantDelta(' tail'));
    await t.pump();
    await t.pump();
    expect(find.text('first'), findsNothing);
    expect(reply(), 'live tail');
    socket.frames.add(const AssistantDelta(' buffered'));
    await visit('other');
    await visit('demo');
    expect(reply(), 'live tail buffered');
    socket.snapshot(const [UserItem('fresh'), AssistantItem('finished')]);
    await t.pumpAndSettle();
    expect(reply(), 'finished');
    expect(find.byType(ResultVisibility), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('reading offset survives reentry and same-page refresh', (t) async {
    final (socket, visit) = await _mount(t);
    final items = [
      for (var i = 0; i < 15; i++) ...[UserItem('Q$i'), AssistantItem('A$i')],
    ];
    socket.snapshot(items);
    await t.pumpAndSettle();
    ScrollPosition position() => t
        .widget<ScrollView>(
          find.byWidgetPredicate((w) => w is ScrollView && w.controller is TranscriptController),
        )
        .controller!
        .position;
    position().pointerScroll(-480);
    await t.pump();
    final offset = position().pixels;
    expect(offset, lessThan(0));
    expect(position().extentAfter, closeTo(480, 1));
    await visit('other');
    await visit('demo');
    expect(position().pixels, closeTo(offset, 1));
    socket.snapshot([...items, const UserItem('new turn'), const AssistantItem('new answer')]);
    await t.pumpAndSettle();
    expect(position().pixels, closeTo(offset, 1));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('evicts old chats and skips unsafe or oversized previews', (t) async {
    final (socket, visit) = await _mount(t);
    for (var i = 0; i < 9; i++) {
      socket.snapshot([UserItem('turn $i'), const AssistantItem('reply')]);
      await t.pump();
      await visit('chat$i');
    }
    await visit('demo');
    expect(find.text('turn 0'), findsNothing);
    await visit('chat7');
    expect(find.text('turn 8'), findsOneWidget);
    socket.frames.add(const CoreError('unavailable'));
    await t.pumpAndSettle();
    expect(find.text('turn 8'), findsNothing);
    for (final row in <TranscriptItem>[
      const RequestItem('q', ChoiceRequest(question: 'choose', options: ['a', 'b']), RequestPending()),
      ToolItem('t', 'tool', {'large': 'x' * 300000}),
    ]) {
      await visit('demo');
      socket.snapshot([const UserItem('not cacheable'), row], running: true);
      await t.pump();
      await visit('other');
      await visit('demo');
      expect(find.text('not cacheable'), findsNothing);
    }
    await t.pumpWidget(const SizedBox());
  });
}
