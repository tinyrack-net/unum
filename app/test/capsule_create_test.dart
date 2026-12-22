import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/session.dart';

void main() {
  testWidgets('capsule requests start one global chat only on confirmation and preserve drafts', (t) async {
    final session = DemoSession('settings.capsules', '/capsules', AppStage.ready);
    addTearDown(session.dispose);
    final count = session.conversations!.length;
    session.drafts.get(null, null).edit(const TextEditingValue(text: 'unfinished'));
    final router = GoRouter(
      initialLocation: '/capsules',
      routes: [
        GoRoute(
          path: '/capsules',
          builder: (context, _) => Scaffold(
            body: TRButton(onPressed: () => createCapsule(context, session), child: const Text('+')),
          ),
        ),
        GoRoute(path: '/c/:id', builder: (_, state) => Text(state.pathParameters['id']!)),
      ],
    );
    addTearDown(router.dispose);
    await t.pumpWidget(
      MaterialApp.router(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        routerConfig: router,
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.text('+')).l10n;
    Future<void> tap(String label) async {
      await t.tap(find.text(label).last);
      await t.pumpAndSettle();
    }

    await tap('+');
    await tap(l.commonCancel);
    expect(find.byType(TREditor), findsNothing);
    await tap('+');
    await t.enterText(find.byType(EditableText), '  ');
    await t.pump();
    final start = find.ancestor(of: find.text(l.capsuleStartChat), matching: find.byType(TRButton));
    expect(t.widget<TRButton>(start).onPressed, isNull);
    await tap(l.commonCancel);
    expect(find.text(l.discardChanges), findsOneWidget);
    await tap(l.commonCancel);
    expect(t.widget<EditableText>(find.byType(EditableText)).controller.text, '  ');
    await t.enterText(find.byType(EditableText), 'discard');
    await t.pump();
    await tap(l.commonCancel);
    await tap(l.commonDiscard);
    expect(find.byType(TREditor), findsNothing);
    expect(session.conversations, hasLength(count));
    await tap('+');
    const request = 'Track expenses\nGroup by month';
    await t.enterText(find.byType(EditableText), ' $request ');
    await t.pump();
    expect(session.conversations, hasLength(count));
    await tap(l.capsuleStartChat);
    expect(session.conversations, hasLength(count + 1));
    final chat = session.conversations!.first;
    expect(chat.project, isNull);
    expect(find.text(chat.id), findsOneWidget);
    final sent = session.backend.history[chat.id]!.whereType<UserItem>().single;
    expect(sent.text, l.capsuleCreationMessage(request));
    expect(sent.attachments, isEmpty);
    expect(session.drafts.get(null, null).value.text, 'unfinished');
  });
}
