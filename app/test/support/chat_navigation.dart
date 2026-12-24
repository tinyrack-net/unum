import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

class NavigationSocket extends ChatConnection {
  NavigationSocket(super.config, {super.onReceive}) : super.transport();
  @override
  void ping() => onReceive?.call();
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
  _Backend(String scenario) : super(scenario, {});
  late final NavigationSocket socket;
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) =>
      socket = NavigationSocket(config, onReceive: onReceive);
}

Future<(NavigationSocket, Future<void> Function(String?))> mountChatNavigation(
  WidgetTester t, {
  VoidCallback? afterFrame,
  String scenario = 'chat.new',
}) async {
  final backend = _Backend(scenario);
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
  Future<void> visit(String? id) async {
    router.go(id == null ? Routes.chat : Routes.conversation(id));
    await t.pump();
    afterFrame?.call();
    await t.pump();
    afterFrame?.call();
    expect(backend.socket.current, id);
  }

  return (backend.socket, visit);
}
