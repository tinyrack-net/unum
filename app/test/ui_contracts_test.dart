import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride, TargetPlatform;
import 'package:unum_app/src/chat/action_facts.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/loading.dart';
import 'package:unum_app/src/pages/settings_page.dart' show SettingsCategory;
import 'package:unum_app/src/settings_framework.dart';

import 'capture_fonts.dart';
import 'capture_scene.dart';

// Review new destinations explicitly. A matching route alone does not prove
// the app actually renders the intended page (redirects, feature gates).
const patterns = <SettingsCategory, Type>{
  SettingsCategory.model: Collection,
  SettingsCategory.instructions: Editing,
  SettingsCategory.agents: Collection,
  SettingsCategory.connect: Preferences,
  SettingsCategory.chat: Preferences,
  SettingsCategory.skills: Collection,
  SettingsCategory.notes: Preferences,
  SettingsCategory.scheduledTasks: Preferences,
  SettingsCategory.environments: Collection,
  SettingsCategory.mcp: Collection,
  SettingsCategory.files: Preferences,
  SettingsCategory.general: Preferences,
  SettingsCategory.users: Collection,
  SettingsCategory.resources: Editing,
  SettingsCategory.archive: Preferences,
  SettingsCategory.policy: Preferences,
  SettingsCategory.vault: Collection,
  SettingsCategory.browser: Collection,
  SettingsCategory.account: Preferences,
  SettingsCategory.thisDevice: Preferences,
  SettingsCategory.about: Information,
  SettingsCategory.developer: Preferences,
};

Future<void> mount(WidgetTester tester, String id) async {
  await tester.pumpWidget(KeyedSubtree(key: ValueKey(id), child: scene(id)));
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(tester.takeException(), isNull, reason: id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadCaptureFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final width in [320.0, 390.0, 1280.0, 1600.0]) {
    testWidgets('settings header spans its pane independently of the bounded form at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.reset);
      await mount(t, 'settings.policy');
      final page = find.byType(SettingsPage).last;
      Finder inside(Finder f) => find.descendant(of: page, matching: f);
      final row = t.getRect(inside(find.byType(TRSelect<String>)).first);
      final advanced = t.getRect(inside(find.byType(TRNavigationRow)).first);
      expect(inside(find.textContaining('This mode saves automatically')), findsNothing);
      expect(row.height, 48);
      expect(advanced.left, row.left);
      expect(advanced.right, row.right);
      if (width >= 1280) {
        expect(row.width, 768);
        final header = inside(find.byType(TRPaneHeader)).first;
        final pane = t.getRect(header);
        final title = t.getRect(inside(find.text('Permissions')).first);
        expect(pane.width, t.getRect(page).width);
        expect(title.left, pane.left + TRPaneHeader.inlineInsetFor(pane.width));
        expect(title.left, lessThan(row.left));
        expect(title.center.dy, closeTo(pane.center.dy, .5));
        expect(t.getRect(page).center.dx, row.center.dx);
      }
      await t.tap(inside(find.text("Default permission").first));
      await t.pumpAndSettle();
      expect(find.textContaining('running capsules in the browser after source changes'), findsOneWidget);
      expect(find.byType(TRDrawer), width < 600 ? findsOneWidget : findsNothing);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  test('settings inventory covers exactly the registered destinations', () {
    expect(patterns.keys, unorderedEquals(SettingsCategory.destinations));
    expect(captureScenario('settings.policy.loading'), isNull);
    expect(captureScenario('settings.mcp.empty.error'), isNull);
  });
  for (final width in [390.0, 1280.0]) {
    testWidgets('stop-all target follows other secondary actions at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.reset);
      debugDefaultTargetPlatformOverride = width == 1280 ? TargetPlatform.windows : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await mount(t, 'chat.agents');
      await t.tap(find.byKey(const ValueKey('agents-pill')));
      await t.pump();
      await t.pump(const Duration(milliseconds: 350));
      Finder action(String label) =>
          find.byWidgetPredicate((w) => w is TRIconButton && w.label == label).first;
      final stop = t.getSize(action('Stop all agents'));
      expect(stop, Size.square(width == 390 ? 48 : 32));
      expect(stop, t.getSize(action('Copy message')));
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  for (final width in [320.0, 390.0, 1280.0]) {
    testWidgets('approval face clears the preview and card without reducing the target at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 844);
      addTearDown(t.view.reset);
      debugDefaultTargetPlatformOverride = width == 1280 ? TargetPlatform.windows : TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await mount(t, 'chat.approval');
      final request = find.byType(TRChatRequestCard);
      final box = t.getRect(find.descendant(of: request, matching: find.byType(DecoratedBox)).first);
      expect(find.byType(TRCodeBlock), findsNothing);
      final facts = t.getRect(find.descendant(of: request, matching: find.byType(ActionFacts)).first);
      final action = find.widgetWithText(TRButton, 'Allow once');
      final target = t.getRect(action);
      final face = t.getRect(
        find
            .descendant(
              of: action,
              matching: find.byWidgetPredicate(
                (w) => w is AnimatedContainer && w.decoration is BoxDecoration,
              ),
            )
            .first,
      );
      final menu = t.getRect(find.descendant(of: request, matching: find.byType(TRMenu)).last);
      final options = t.getRect(
        find.descendant(of: find.byType(TRMenu), matching: find.byType(TRButton)).last,
      );
      expect(target.right, options.left);
      expect(options.width, width < 600 ? 48 : 40);
      expect(menu, target.expandToInclude(options));
      expect(target.height, width < 600 ? 48 : 40);
      expect(face.height, width < 600 ? 40 : 32);
      expect(face.center, target.center);
      expect(face.center.dy, closeTo(menu.center.dy, .5));
      final deny = t.getRect(find.widgetWithText(TRButton, 'Deny'));
      expect(deny.top - facts.bottom, closeTo(TRSpacing.medium, .5));
      expect(box.bottom - TRControlMetrics.borderWidth - face.bottom, closeTo(TRSpacing.large, .5));
      if (deny.top == target.top) expect(face.top - facts.bottom, closeTo(TRSpacing.large, .5));
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
  for (final entry in patterns.entries) {
    final id = entry.key == SettingsCategory.environments ? 'env.default' : 'settings.${entry.key.slug}';
    testWidgets('$id renders its registered pattern', (tester) async {
      await mount(tester, id);
      expect(tester.widget<SettingsPage>(find.byType(SettingsPage)).pattern.runtimeType, entry.value);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    });
  }
  testWidgets('system prompts separate loading, failure and ready', (tester) async {
    for (final suffix in ['.loading', '.error', '']) {
      await mount(tester, 'prompts.system$suffix');
      expect(find.byType(LoadingRegion), suffix == '.loading' ? findsWidgets : findsNothing);
      expect(find.byType(SettingsErrorState), suffix == '.error' ? findsOneWidget : findsNothing);
      expect(find.text('Core principles'), suffix.isEmpty ? findsOneWidget : findsNothing);
      await mount(tester, 'prompts.base$suffix');
      expect(find.byType(LoadingRegion), suffix == '.loading' ? findsWidgets : findsNothing);
      expect(find.byType(SettingsErrorState), suffix == '.error' ? findsOneWidget : findsNothing);
      expect(find.text('Use this prompt'), suffix == '.error' ? findsNothing : findsOneWidget);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 16));
  });
  testWidgets('prompt groups separate loading, failure and ready', (tester) async {
    for (final (id, row) in [('prompts', 'System prompts'), ('prompts.compaction', 'Summary rules')]) {
      for (final suffix in ['.loading', '.error', '']) {
        await mount(tester, '$id$suffix');
        expect(tester.widget<SettingsPage>(find.byType(SettingsPage)).pattern, isA<Collection>());
        expect(find.byType(LoadingRegion), suffix == '.loading' ? findsWidgets : findsNothing);
        expect(find.byType(SettingsErrorState), suffix == '.error' ? findsOneWidget : findsNothing);
        expect(find.text(row), suffix.isEmpty ? findsOneWidget : findsNothing);
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 16));
  });
  testWidgets('a read-only prompt separates loading, failure and ready', (tester) async {
    for (final suffix in ['.loading', '.error', '']) {
      await mount(tester, 'prompts.compaction.main$suffix');
      expect(find.byType(LoadingRegion), suffix == '.loading' ? findsWidgets : findsNothing);
      expect(find.byType(SettingsErrorState), suffix == '.error' ? findsOneWidget : findsNothing);
      expect(find.textContaining('Unum context checkpoint.'), suffix.isEmpty ? findsOneWidget : findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 16));
  });
  testWidgets('agents list separates loading, failure and ready', (tester) async {
    for (final suffix in ['.loading', '.error', '']) {
      await mount(tester, 'settings.agents$suffix');
      expect(find.byType(LoadingRegion), suffix == '.loading' ? findsWidgets : findsNothing);
      expect(find.byType(SettingsErrorState), suffix == '.error' ? findsOneWidget : findsNothing);
      expect(find.text('Default'), suffix.isEmpty ? findsOneWidget : findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 16));
  });
  for (final base in [
    'settings.mcp',
    'settings.skills',
    'settings.vault',
    'env.default',
    'settings.scheduled-tasks.browse',
  ]) {
    testWidgets('$base separates loading, failure, empty and ready', (tester) async {
      final prefix = base == 'env.default' ? 'env' : base;
      for (final state in ['loading', 'error', 'empty', 'ready']) {
        final id = state == 'ready'
            ? base
            : state == 'empty'
            ? '${prefix.replaceFirst('.browse', '')}.empty'
            : '$prefix.$state';
        await mount(tester, id);
        expect(tester.widget<SettingsPage>(find.byType(SettingsPage)).pattern, isA<Collection>(), reason: id);
        expect(find.byType(LoadingRegion), state == 'loading' ? findsWidgets : findsNothing, reason: id);
        expect(find.byType(SettingsErrorState), state == 'error' ? findsOneWidget : findsNothing, reason: id);
        expect(find.byType(SettingsEmptyState), state == 'empty' ? findsOneWidget : findsNothing, reason: id);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 16));
    });
  }
  testWidgets('host failure keeps environments visible beside retry', (tester) async {
    await mount(tester, 'env.hosts-error');
    expect(find.byType(SettingsErrorState), findsOneWidget);
    expect(find.text('Studio 1'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final id in [
    'settings.scheduled-tasks.empty',
    'settings.capsules.empty',
    'settings.notes.empty',
    'settings.mcp.empty',
    'settings.skills.empty',
    'env.empty',
    'settings.model.empty',
  ]) {
    testWidgets('$id uses the same create action in the header and empty state', (tester) async {
      await mount(tester, id);
      final page = tester.widget<SettingsPage>(find.byType(SettingsPage));
      if (id == 'env.empty') {
        expect(find.text('Pair standalone envd'), findsOneWidget);
        expect(find.textContaining('Use this computer'), findsOneWidget);
      }
      final create = (page.pattern as Collection).create!.invoke;
      expect(create, isNotNull);
      expect(tester.widget<SettingsEmptyState>(find.byType(SettingsEmptyState)).onPressed, same(create));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  for (final (base, pending, index) in [
    ('settings.scheduled-tasks.browse', 'settings.scheduled-tasks.browse.loading', 0),
    ('settings.mcp', 'settings.mcp.loading', 0),
    ('settings.skills', 'settings.skills.loading', 0),
    ('prompts', 'prompts.loading', 0),
    ('prompts.system', 'prompts.system.loading', 0),
    ('prompts.compaction', 'prompts.compaction.loading', 0),
    ('settings.vault', 'settings.vault.loading', 0),
    ('env.default', 'env.loading', 0),
    ('settings.account', 'settings.account.loading', 0),
  ]) {
    for (final width in [390.0, 1280.0]) {
      testWidgets('$base first list row keeps its bounds at $width', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, 844);
        addTearDown(tester.view.reset);
        Future<(Rect, double, double?)> firstRow(String id) async {
          await mount(tester, id);
          final page = find.byType(SettingsPage);
          final scope = base == 'settings.account'
              ? find.descendant(of: page, matching: find.byType(TRSettingsSection)).last
              : page;
          final row = find.descendant(of: scope, matching: find.byType(TRNavigationRow)).at(index);
          final config = tester.widget<TRNavigationRow>(row);
          double left(Widget child) =>
              tester.getTopLeft(find.descendant(of: row, matching: find.byWidget(child))).dx;
          return (
            tester.getRect(row),
            left(config.label),
            // Read-only skills use a lock rather than a toggle; compare the
            // shared outer edge, not the width of two different controls.
            config.trailing == null
                ? null
                : tester.getTopRight(find.descendant(of: row, matching: find.byWidget(config.trailing!))).dx,
          );
        }

        final loading = await firstRow(pending);
        final ready = await firstRow(base);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 16));
        expect(loading, ready);
      });
    }
  }
}
