import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/settings_framework.dart';

void main() {
  for (final (category, id) in const [
    ('model', 'demo'),
    ('environments', 'env-studio-1'),
    ('account', 'demo-2'),
  ]) {
    for (final width in [390.0, 1240.0]) {
      testWidgets('$category: direct link, dirty draft and system Back at $width', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = Size(width, 870);
        addTearDown(t.view.reset);
        final path = '/settings/$category';
        final detail = '$path/$id';
        final session = DemoSession('settings.$category', detail, AppStage.ready);
        addTearDown(session.dispose);
        final router = buildRouter(session);
        addTearDown(router.dispose);
        await t.pumpWidget(
          MaterialApp.router(
            routerConfig: router,
            localizationsDelegates: appDelegates,
            theme: TinyrackTheme.light(),
          ),
        );
        await t.pumpAndSettle();
        final editor = find.byWidgetPredicate((w) => w is SettingsPage && w.pattern is Editing);
        expect(router.routeInformationProvider.value.uri.path, detail);
        expect(editor, findsOneWidget);
        expect(find.byType(TRDialog), findsNothing);
        final l = t.element(editor).l10n;
        Editing pattern() => t.widget<SettingsPage>(editor).pattern as Editing;
        expect(pattern().save, isNull);
        final field = find.descendant(of: editor, matching: find.byType(EditableText)).first;
        final updated = category == 'account' ? 'updated@example.test' : 'Updated name';
        await t.enterText(field, updated);
        await t.pumpAndSettle();
        expect(pattern().save, isNotNull);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        expect(find.text(l.discardChanges), findsOneWidget);
        await t.tap(find.text(l.commonCancel));
        await t.pumpAndSettle();
        expect(router.routeInformationProvider.value.uri.path, detail);
        expect(t.widget<EditableText>(field).controller.text, updated);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        await t.tap(find.text(l.commonDiscard));
        await t.pumpAndSettle();
        expect(router.routeInformationProvider.value.uri.path, path);
        expect(editor, findsNothing);
      });
    }
  }
}
