import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';

void main() {
  test('main summary is separate from normal pages and optional on old servers', () {
    const base = {'id': '1', 'created_at': 1, 'updated_at': 1, 'title': 'Unum'};
    final page = ConversationPage.fromJson({
      'main': {...base, 'id': '2', 'is_main': true},
      'items': [base],
      'next_cursor': 'next',
    });
    expect(page.main!.isMain, isTrue);
    expect(page.items.single.isMain, isFalse);
    expect(page.nextCursor, 'next');
    expect(ConversationPage.fromJson({'items': []}).main, isNull);
  });

  for (final start in [Routes.home, Routes.chat, Routes.conversation('demo')]) {
    testWidgets('main chat only takes over default navigation: $start', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 800);
      addTearDown(t.view.reset);
      final session = Scenario.find('chat.main')!.create()..initialRoute = start;
      addTearDown(session.dispose);
      final rows = session.conversations!;
      if (start == Routes.home) session.conversations = null;
      await t.pumpWidget(
        LocaleScope(
          notifier: LocaleController.preview(const Locale('en')),
          child: UnumApp(session: session),
        ),
      );
      await t.pump();
      if (start == Routes.home) session.addConversation(rows.firstWhere((c) => c.isMain));
      await t.pumpAndSettle();
      final router = GoRouter.of(t.element(find.byType(TRChatComposer)));
      expect(router.state.uri.path, start == Routes.home ? '/c/main' : start);
      Finder row(String text) => find.ancestor(of: find.text(text), matching: find.byType(TRNavigationRow));
      final search = t.getRect(row('Search'));
      final files = t.getRect(row('Files'));
      final main = t.getRect(row('Unum'));
      final create = t.getRect(row('New chat'));
      expect(main.size, search.size);
      expect(create.size, search.size);
      expect(main.top, TRSpacing.medium);
      expect(main.left, search.left);
      expect(create.left, search.left);
      expect(search.top - main.top, create.top - files.top);
      expect(main.top, lessThan(search.top));
      await t.tap(row('New chat'));
      await t.pumpAndSettle();
      expect(router.state.uri.path, '/new');
      await t.tap(row('Unum'));
      await t.pumpAndSettle();
      expect(router.state.uri.path, '/c/main');
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
