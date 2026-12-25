import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/context_meter.dart';
import 'package:unum_app/src/chat/context_state.dart';
import 'package:unum_app/src/chat/chat_setup.dart';
import 'package:unum_app/src/chat/model_picker.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

Map<String, dynamic> _usage(int history) => {
  'model': 'model',
  'window': 10000,
  'fixed': 100,
  'history': history,
  'budget': 9900,
  'summary': 0,
  'compact_at': 7920,
};

Opened _snapshot(String? id, int request, int revision, {bool running = false}) => CoreEvent.fromJson({
  'type': 'opened',
  'id': id,
  'running': running,
  'items': [],
  'revision': revision,
  'request_id': request,
  'usage': _usage(400),
}) as Opened;

ContextUsage _event(String? id, int revision, {int? request}) => CoreEvent.fromJson({
  'type': 'context_usage',
  'id': id,
  'revision': revision,
  'request_id': request,
  'usage': _usage(500),
}) as ContextUsage;

class _Backend extends DemoBackend {
  _Backend() : super('chat.new', {});
  late _Socket socket;
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => socket = _Socket(config);
}

class _Socket extends ChatConnection {
  _Socket(super.config) : super.transport();
  final frames = StreamController<CoreEvent>();
  @override
  Stream<CoreEvent> get events => frames.stream;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() => frames.close();
  late int opened;
  ModelSelection? selection;
  final previews = <int>[];
  final sends = <ModelSelection?>[];
  @override
  void send(String text, {ModelSelection? selection, List<ChatAttachment> attachments = const []}) =>
      sends.add(selection);
  @override
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) {
    opened = requestId;
    this.selection = selection;
  }

  @override
  void usage({required int requestId, ModelSelection? selection}) {
    previews.add(requestId);
    this.selection = selection;
  }
}

void main() {
  for (final width in [390.0, 1280.0]) {
    testWidgets('header chooses agent and model for the next message at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 844);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _Backend();
      backend.resources['/api/agents'] = const AgentProfiles(
        revision: 1,
        defaultId: 'writer',
        agents: [
          AgentProfile(id: 'writer', name: 'Writer', model: ModelSelection('demo', 'demo-fast')),
          AgentProfile(id: 'review', name: 'Reviewer', description: 'Inspect changes', enabled: false),
        ],
      ).toJson();
      backend.resources['/api/settings/providers/demo/options'] = {
        'efforts': ['low', 'high'],
        'default_effort': null,
      };
      final session = DemoSession('chat.new', Routes.chat, AppStage.ready)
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
      await tester.pumpAndSettle();
      final socket = backend.socket;
      socket.frames.add(_snapshot(null, socket.opened, 12));
      await tester.pumpAndSettle();
      ChatSetup setup() => tester.widget<ChatSetup>(find.byType(ChatSetup));
      ModelSelect models() => tester.widget<ModelSelect>(find.byType(ModelSelect));
      final reset = find.text('Reset to agent defaults');
      // The transcript and its composer must not gain a control.
      expect(find.byType(ModelSelect), findsNothing);
      await tester.tap(find.byType(ChatSetup));
      await tester.pumpAndSettle();
      expect(find.byType(TRDrawer), width < 600 ? findsOneWidget : findsNothing);
      expect(setup().agent?.name, 'Writer');
      expect(models().value?.model, 'demo-fast');
      expect(reset, findsNothing);
      Future<void> pick(String current, String next, {String? absent}) async {
        await tester.tap(find.text(current).last);
        await tester.pumpAndSettle();
        if (absent != null) expect(find.text(absent), findsNothing);
        await tester.tap(find.text(next).last);
        await tester.pumpAndSettle();
      }

      // Each list holds one kind of thing. The panel stays open between picks.
      await pick('Writer', 'Reviewer', absent: 'demo');
      expect(socket.selection?.toJson(), {'mode': 'agent', 'agent_id': 'review'});
      expect(models().value, (provider: 'demo', model: 'demo'));
      await pick('demo', 'demo-fast', absent: 'Writer');
      expect(setup().agent?.id, 'review');
      final pinned = {'mode': 'pinned', 'agent_id': 'review', 'provider': 'demo', 'model': 'demo-fast'};
      expect(socket.selection?.toJson(), pinned);
      await pick('Auto', 'High');
      expect(socket.selection?.toJson(), {...pinned, 'effort': 'high'});
      // Levels differ between models, so a model change drops the level.
      await pick('demo-fast', 'demo');
      expect(socket.selection?.toJson(), {'mode': 'agent', 'agent_id': 'review'});
      expect(reset, findsNothing);
      await pick('Auto', 'High');
      expect(socket.selection?.toJson(), {...pinned, 'model': 'demo', 'effort': 'high'});
      await tester.ensureVisible(reset);
      await tester.tap(reset);
      await tester.pumpAndSettle();
      expect(socket.selection?.toJson(), {'mode': 'agent', 'agent_id': 'review'});
      // Choosing an agent drops the model and level set over the last one.
      await pick('demo', 'demo-fast');
      await pick('Reviewer', 'Writer');
      expect(socket.selection?.toJson(), {'mode': 'agent', 'agent_id': 'writer'});
      expect(models().value?.model, 'demo-fast');
      await pick('Writer', 'Reviewer');
      if (width < 600) {
        Navigator.of(tester.element(find.byType(TRDrawer))).pop();
      } else {
        await tester.tap(find.byType(ChatSetup));
      }
      await tester.pumpAndSettle();
      expect(socket.sends, isEmpty);
      final composer = tester.widget<TRChatComposer>(find.byType(TRChatComposer));
      composer.controller!.text = 'go';
      await tester.pumpAndSettle();
      composer.onSend('go');
      expect(socket.sends.single?.toJson(), {'mode': 'agent', 'agent_id': 'review'});
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('chat requests only explicit changes, restores pending model and supports old servers', (
    tester,
  ) async {
    final backend = _Backend();
    backend.resources.remove('/api/agents');
    final session = DemoSession('chat.new', Routes.chat, AppStage.ready)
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
    await tester.pumpAndSettle();
    final socket = backend.socket;
    socket.frames.add(_snapshot(null, socket.opened, 12));
    await tester.pumpAndSettle();
    expect(socket.previews, isEmpty);
    ContextUsage? reading() => tester.widget<ContextMeter>(find.byType(ContextMeter)).usage;
    expect(reading()!.history, 400);
    tester.widget<TRChatComposer>(find.byType(TRChatComposer)).controller!.text = 'unsent';
    await tester.pumpAndSettle();
    expect(socket.previews, isEmpty);
    expect(reading()!.history, 400);
    tester.widget<ChatSetup>(find.byType(ChatSetup)).onChanged(const ModelSelection('demo', 'demo-fast'));
    await tester.pumpAndSettle();
    final first = socket.previews.single;
    expect(first, greaterThan(socket.opened));
    expect(socket.selection!.model, 'demo-fast');
    session.queries.mutation(Uri.parse('/api/settings/providers/demo'));
    await tester.pumpAndSettle();
    expect(socket.previews.last, greaterThan(first));
    socket.frames.add(_event(null, 12, request: first));
    await tester.pumpAndSettle();
    expect(reading(), isNull);
    socket.frames.add(_event(null, 12, request: socket.previews.last));
    await tester.pumpAndSettle();
    expect(reading()!.history, 500);
    socket.frames.add(const CoreError(ChatConnection.disconnected));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    final next = backend.socket;
    expect(next.opened, greaterThan(socket.previews.last));
    expect(next.selection!.model, 'demo-fast');
    next.frames.add(const Opened(null, [], running: false));
    await tester.pumpAndSettle();
    expect(next.previews.single, greaterThan(next.opened));
    next.frames.add(ContextUsage.fromJson(_usage(99)));
    await tester.pumpAndSettle();
    expect(reading()!.history, 99);
    final catalog = backend.resources['/api/settings/providers'] as Map;
    catalog['default_model'] = {'provider': 'other', 'model': 'other'};
    (catalog['providers'] as List).first['id'] = 'other';
    backend.resources['/api/settings/providers/other/models'] = ['other'];
    session.queries.mutation(Uri.parse('/api/settings/providers/demo'));
    await tester.pumpAndSettle();
    expect(next.selection, isNull);
    expect(next.previews, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
  });
  test('project drafts share a null id but not a preview or snapshot', () {
    final state = ChatContextState();
    final old = state.open(null);
    final current = state.open(null);
    expect(current, greaterThan(old));
    expect(state.opened(_snapshot(null, old, 0)), isFalse);
    expect(state.opened(_snapshot(null, current, 0)), isTrue);
    expect(state.update(_event(null, 0, request: old)), isFalse);
    expect(state.update(_event(null, 0, request: current)), isTrue);
    expect(state.usage!.history, 500);
    final preview = state.preview();
    state.created('new');
    expect(state.update(_event(null, 0, request: preview)), isFalse);
    expect(state.update(_event('new', 1)), isTrue);
  });

  test('model change during open keeps the transcript but supersedes both meter replies', () {
    final state = ChatContextState();
    final open = state.open('a');
    final first = state.preview();
    final second = state.preview();
    expect(second, greaterThan(first));
    expect(state.opened(_snapshot('a', open, 6)), isTrue);
    expect(state.usage, isNull);
    expect(state.update(_event('a', 6, request: open)), isFalse);
    expect(state.update(_event('a', 6, request: first)), isFalse);
    expect(state.update(_event('a', 6, request: second)), isTrue);
    expect(state.update(_event('a', 6)), isFalse);
    final preSend = state.preview();
    state.invalidatePreview();
    expect(state.update(_event('a', 6, request: preSend)), isFalse);
    expect(state.update(_event('a', 7)), isTrue);
    expect(state.update(_event('a', 7, request: preSend)), isFalse);
  });

  test('running snapshots, out of order broadcasts, reconnect and scope changes', () {
    final state = ChatContextState();
    final open = state.open('a');
    expect(state.opened(_snapshot('a', open, 19, running: true)), isTrue);
    expect(state.usage!.history, 400);
    expect(state.update(_event('a', 18)), isFalse);
    expect(state.update(_event('a', 20)), isTrue);
    expect(state.update(_event('a', 20, request: open)), isFalse);
    final reconnect = state.open('a', reconnect: true);
    expect(state.usage!.history, 500);
    expect(state.update(_event('a', 21)), isFalse);
    expect(state.opened(_snapshot('a', reconnect, 0)), isTrue);
    expect(state.update(_event('a', 1)), isTrue);
    final next = state.open('b');
    expect(state.opened(_snapshot('b', next, 0)), isTrue);
    expect(state.update(_event('a', 99)), isFalse);
    expect(state.update(_event(null, 99)), isFalse);
    expect(state.update(ContextUsage.fromJson(_usage(1))), isFalse);
  });

  test('unversioned events are accepted for legacy opens', () {
    final state = ChatContextState()..open('a');
    expect(state.opened(const Opened('a', [], running: false)), isTrue);
    expect(state.update(ContextUsage.fromJson(_usage(200))), isTrue);
  });

  for (final width in [390.0, 1200.0]) {
    testWidgets('open context at $width tracks usage and compact eligibility independently', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 800);
      addTearDown(tester.view.reset);
      final before = ContextUsage.fromJson(_usage(200));
      final after = ContextUsage.fromJson({..._usage(600), 'measured': true, 'window_source': 'provider'});
      int calls = 0;
      Future<void> render(ContextUsage? usage, {bool enabled = true}) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: TinyrackTheme.light(),
            localizationsDelegates: appDelegates,
            home: Scaffold(
              body: Center(
                child: ContextMeter(usage: usage, compact: enabled ? () => calls++ : null),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      final action = find.widgetWithText(TRButton, 'Summarize older messages');
      bool enabled() => tester.widget<TRButton>(action).onPressed != null;
      await render(before);
      await tester.tap(find.byType(TRChatUsageMeter));
      await tester.pumpAndSettle();
      expect(find.text('Conversation: 200', findRichText: true), findsOneWidget);
      expect(find.text('About 300 / 10,000', findRichText: true), findsOneWidget);
      expect(enabled(), isTrue);
      expect(find.text('Window source: Default limit', findRichText: true), findsOneWidget);
      for (final (source, label) in [('configured', 'Custom setting'), ('known', 'Built-in model limit')]) {
        await render(ContextUsage.fromJson({..._usage(200), 'window_source': source}));
        expect(find.text('Window source: $label', findRichText: true), findsOneWidget);
      }
      await render(before, enabled: false);
      expect(enabled(), isFalse);
      await render(after, enabled: false);
      expect(find.text('Conversation: 600', findRichText: true), findsOneWidget);
      expect(find.text('700 / 10,000', findRichText: true), findsOneWidget);
      expect(enabled(), isFalse);
      expect(find.text('Window source: Provider', findRichText: true), findsOneWidget);
      await render(null);
      expect(find.textContaining('Window source:', findRichText: true), findsNothing);
      expect(find.text('Conversation: 600', findRichText: true), findsNothing);
      expect(enabled(), isFalse);
      await render(ContextUsage.fromJson(_usage(0)));
      expect(enabled(), isFalse);
      await render(after);
      expect(enabled(), isTrue);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(action, findsNothing);
    });
  }
}
