import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/session.dart';

class _Backend extends DemoBackend {
  _Backend() : super('settings.capsules', {});
  @override
  ChatConnection chat(CoreConfig config, void Function()? onReceive) => _Rejecting(config);
}

class _Rejecting extends ChatConnection {
  _Rejecting(super.config) : super.transport();
  final frames = StreamController<CoreEvent>();
  @override
  Stream<CoreEvent> get events => frames.stream;
  @override
  Future<void> connect() async {}
  @override
  Future<void> close() => frames.close();
  @override
  void open(String? id, {String? project, required int requestId, ModelSelection? selection}) =>
      frames.add(const CoreError('Model unavailable'));
}

void main() {
  testWidgets('a rejected capsule request keeps its text and explains why in the editor', (t) async {
    final backend = _Backend();
    final session = DemoSession('settings.capsules', '/capsules', AppStage.ready)
      ..config = CoreConfig(baseUrl: demoOrigin, token: 'demo', backend: backend);
    final router = GoRouter(
      initialLocation: '/capsules',
      routes: [
        GoRoute(
          path: '/capsules',
          builder: (context, _) => Scaffold(
            body: TRButton(onPressed: () => createCapsule(context, session), child: const Text('+')),
          ),
        ),
      ],
    );
    addTearDown(session.dispose);
    addTearDown(router.dispose);
    addTearDown(backend.client.close);
    addTearDown(backend.gate.dispose);
    await t.pumpWidget(
      MaterialApp.router(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        routerConfig: router,
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.text('+')).l10n;
    await t.tap(find.text('+'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(EditableText), 'Track expenses');
    await t.pump();
    await t.tap(find.text(l.capsuleStartChat));
    await t.pumpAndSettle();
    expect(find.byType(TREditor), findsOneWidget);
    expect(find.text('Model unavailable'), findsOneWidget);
    expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, 'Track expenses');
    await t.enterText(find.byType(EditableText), 'Track income');
    await t.pump();
    expect(find.text('Model unavailable'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
