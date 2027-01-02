import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

class _LibraryApi implements CoreApi {
  @override
  Future<CapsulePage> capsulePage({String q = '', String? cursor, String? id}) async => CapsulePage(const [
    CapsuleSummary('view', 'Clock', 4, hasView: true),
    CapsuleSummary('tool', 'Report', 3, tools: ['run']),
    CapsuleSummary('blocked', 'Budget', 2, hasView: true, runAllowed: false),
  ]);
  @override
  dynamic noSuchMethod(Invocation invocation) => fail('Unexpected ${invocation.memberName}');
}

class _LibrarySession extends AppSession {
  _LibrarySession() : super.demo();
  @override
  final api = _LibraryApi();
}

void main() {
  testWidgets('examples fill an editable draft without sending or overwriting it', (t) async {
    final session = DemoSession('settings.capsules', '/capsules', AppStage.ready);
    addTearDown(session.dispose);
    final count = session.conversations!.length;
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: Builder(
            builder: (context) =>
                TRButton(onPressed: () => createCapsule(context, session), child: const Text('+')),
          ),
        ),
      ),
    );
    final l = t.element(find.text('+')).l10n;
    await t.tap(find.text('+'));
    await t.pumpAndSettle();
    await t.tap(find.text(l.capsuleLibraryTimer));
    await t.pumpAndSettle();
    final field = find.byType(EditableText);
    expect(t.widget<EditableText>(field).controller.text, l.capsuleLibraryTimerExample);
    await t.enterText(field, 'my draft');
    await t.pump();
    final other = find.ancestor(of: find.text(l.capsuleLibraryExpenses), matching: find.byType(TRButton));
    expect(t.widget<TRButton>(other).onPressed, isNull);
    expect(session.conversations, hasLength(count));
  });
  testWidgets('only executable views carry a launch revision', (t) async {
    final session = _LibrarySession();
    addTearDown(session.dispose);
    final router = GoRouter(
      initialLocation: Routes.capsules,
      routes: [
        GoRoute(
          path: Routes.capsules,
          builder: (_, _) => Scaffold(body: CapsulesSettings(session: session)),
          routes: [
            GoRoute(
              path: ':id',
              builder: (_, state) => Text(switch (state.extra) {
                CapsuleLaunch launch => 'run ${launch.id}:${launch.revision}',
                _ => 'details ${state.pathParameters['id']}',
              }),
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await t.pumpWidget(
      MaterialApp.router(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.dark(),
        routerConfig: router,
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.text('Clock')).l10n;
    expect(find.text(l.statusBlocked), findsOneWidget);
    expect(find.textContaining(l.capsuleAutomation), findsNothing);
    final menu = find.byWidgetPredicate((w) => w is TRMenu && w.label == l.commonOptions('Report'));
    final card = find.ancestor(of: find.text('Report'), matching: find.byType(TRCard));
    final frame = t.getRect(card);
    final button = t.getRect(menu);
    final inset = button.top - frame.top;
    expect(inset, greaterThan(0));
    expect(frame.right - button.right, closeTo(inset, .01));
    final down = await t.startGesture(button.center);
    await t.pump();
    await t.pump(const Duration(milliseconds: 170));
    expect(t.getRect(menu), button);
    expect(t.getRect(card), frame);
    await down.cancel();
    await t.pumpAndSettle();
    Future<void> switchTo(String label) async {
      await t.tap(find.byWidgetPredicate((w) => w is TRMenu && w.label == l.chatView));
      await t.pumpAndSettle();
      await t.tap(find.text(label).last);
      await t.pumpAndSettle();
    }

    await switchTo(l.filesListView);
    expect(find.textContaining(l.capsuleAutomation), findsNothing);
    expect(find.ancestor(of: find.text('Clock'), matching: find.byType(TRNavigationRow)), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is TRMenu && w.label == l.commonOptions('Clock')), findsOneWidget);
    await switchTo(l.filesGridView);
    expect(find.byType(TRPreviewGrid), findsOneWidget);
    for (final (title, expected) in [
      ('Budget', 'details blocked'),
      ('Report', 'details tool'),
      ('Clock', 'run view:4'),
    ]) {
      await t.tap(find.text(title));
      await t.pumpAndSettle();
      expect(find.text(expected), findsOneWidget);
      router.pop();
      await t.pumpAndSettle();
    }
  });
}
