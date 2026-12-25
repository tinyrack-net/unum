import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/widgets.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final loader = FontLoader('packages/tinyrack_ui/PretendardJPVariable')
      ..addFont(rootBundle.load('packages/tinyrack_ui/assets/fonts/PretendardJPVariable.ttf'));
    await loader.load();
  });

  Future<Offset> check(WidgetTester t, SettingsCategory category, Locale locale, Scenario scene) async {
    final l = lookupAppLocalizations(locale);
    final text = category.description(l);
    final reason = '$category $locale ${scene.id} ${scene.flags}';
    expect(text.trim(), isNotEmpty, reason: reason);
    await t.pumpWidget(
      LocaleScope(
        notifier: LocaleController.preview(locale),
        child: UnumApp(session: scene.create()),
      ),
    );
    await t.pump();
    await t.pump(const Duration(milliseconds: 400));
    final intro = find.text(text);
    expect(intro, findsNothing, reason: reason);
    final body = t.widget<PageBody>(find.byType(PageBody).last);
    expect(body.children, isNotEmpty);
    final origin = t.getTopLeft(find.byWidget(body.children.first));
    await t.pumpWidget(const SizedBox.shrink());
    // A demo loading response never completes. Drain the transport timeout in fake time.
    if (scene.flags.contains(DemoFlag.loading)) await t.pump(const Duration(seconds: 15));
    return origin;
  }

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('categories start on the same rail without introductions ($locale)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 800);
      Offset? origin;
      for (final category in SettingsCategory.destinations) {
        final scene = Scenario.all.firstWhere((s) => s.route == Routes.settingsCategory(category));
        final position = await check(t, category, locale, scene);
        origin ??= position;
        expect(position, origin, reason: category.name);
      }
    });
  }

  testWidgets('collection states keep the same content origin', (t) async {
    final scene = Scenario.find('settings.skills')!;
    Offset? origin;
    for (final state in [
      scene,
      scene.withFlags({DemoFlag.loading}),
      scene.withFlags({DemoFlag.error}),
      Scenario.find('settings.skills.empty')!,
    ]) {
      final position = await check(t, SettingsCategory.skills, const Locale('ko'), state);
      origin ??= position;
      expect(position, origin);
    }
  });
}
