import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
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
    const direct = {
      SettingsCategory.model,
      SettingsCategory.agents,
      SettingsCategory.environments,
      SettingsCategory.account,
      SettingsCategory.about,
      SettingsCategory.developer,
    };
    if (direct.contains(category)) {
      expect(intro, findsNothing, reason: reason);
      final body = t.widget<PageBody>(find.byType(PageBody).last);
      expect(body.children, isNotEmpty);
      final first = find.byWidget(body.children.first);
      final origin = t.getTopLeft(first);
      await t.pumpWidget(const SizedBox.shrink());
      if (scene.flags.contains(DemoFlag.loading)) await t.pump(const Duration(seconds: 15));
      return origin;
    }
    expect(intro, findsOneWidget, reason: reason);
    final page = t.widget<PageBody>(find.ancestor(of: intro, matching: find.byType(PageBody)));
    final first = page.children.first as TRText;
    expect(first.data, text, reason: reason);
    expect(first.variant, TRTextVariant.bodySm);
    expect(first.color, TRTextColor.muted);
    // A second loose paragraph below a list would split the page guidance again.
    // Put control-specific help in the field or section that owns it.
    expect(
      page.children.skip(1).whereType<TRText>().where((w) => w.color == TRTextColor.muted),
      isEmpty,
      reason: reason,
    );
    final paragraph = t.renderObject<RenderParagraph>(intro);
    expect(paragraph.maxLines, isNull, reason: reason);
    final boxes = paragraph.getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: text.length));
    expect(boxes.map((b) => b.top).toSet().length, inInclusiveRange(1, 2), reason: reason);
    final origin = t.getTopLeft(intro);
    await t.pumpWidget(const SizedBox.shrink());
    // A demo loading response never completes. Drain the transport timeout in fake time.
    if (scene.flags.contains(DemoFlag.loading)) await t.pump(const Duration(seconds: 15));
    return origin;
  }

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets('categories start on the same rail with only purposeful introductions ($locale)', (t) async {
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

  testWidgets('collection states never replace or move the introduction', (t) async {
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
