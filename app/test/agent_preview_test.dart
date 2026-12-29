import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

void main() {
  const id = 'c06840cd-3515-4100-947d-633b039c7ba0';
  test('preview requires developer access and preserves block order', () async {
    final session = DemoSession('agents.preview', Routes.agentPreview(id), AppStage.ready);
    addTearDown(session.dispose);
    final result = await session.agentPreview(id);
    expect(result.blocks.map((b) => b.text).join(), result.prompt);
    session.developer = false;
    await expectLater(session.agentPreview(id), throwsStateError);
  });
  testWidgets('preview tabs separate initial tools, catalog, skills and omissions', (t) async {
    await t.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final session = DemoSession('agents.preview', Routes.agentPreview(id), AppStage.ready);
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
    expect(find.text('Full prompt'), findsOneWidget);
    for (final (tab, item) in [
      ('Tools', 'file_read'),
      ('Skills', 'files'),
      ('Excluded', 'Blocked by permissions'),
    ]) {
      final target = find.text(tab).first;
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      await t.tap(target);
      await t.pumpAndSettle();
      expect(find.text(item), findsOneWidget);
    }
  });
}
