import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

// Check the actual route tree, not just the convenience URL builders.
Iterable<String> _paths(List<RouteBase> routes, [String parent = '']) sync* {
  for (final route in routes) {
    var path = parent;
    if (route is GoRoute) {
      path = route.path.startsWith('/') ? route.path : '$parent/${route.path}';
      if (path.startsWith('/settings/')) yield path;
    }
    yield* _paths(route.routes, path);
  }
}

void main() {
  testWidgets('settings routes include only inventoried destinations and redirects', (t) async {
    final session = AppSession();
    final router = buildRouter(session);
    addTearDown(router.dispose);
    expect(
      _paths(router.configuration.routes),
      unorderedEquals([
        for (final c in SettingsCategory.values) Routes.settingsCategory(c),
        for (final suffix in [
          'search',
          'files/browse',
          'archive/browse',
          'notes/browse',
          'notes/browse/:id',
          'devices',
          'features',
          ':unknown',
          'skills/:id',
          'notes/:id',
          'capsules/:id',
          'scheduled-tasks/browse',
          'scheduled-tasks/:task',
          'scheduled-tasks/:task/edit',
          'scheduled-tasks/:task/duplicate',
        ])
          '/settings/$suffix',
      ]),
    );
  });

  test('each category and collection state is reachable in the offline demo', () {
    final routes = Scenario.all.map((s) => s.route).toSet();
    for (final category in SettingsCategory.destinations) {
      expect(routes, contains(Routes.settingsCategory(category)));
    }
    for (final slug in [
      'notes',
      'skills',
      'mcp',
      'files',
      'capsules',
      'vault',
      'scheduled-tasks',
      'account',
      'environments',
    ]) {
      final id = slug == 'environments' ? 'env.default' : 'settings.$slug';
      expect(Scenario.find(id)?.route, slug == 'capsules' ? Routes.capsules : '/settings/$slug');
      expect(
        availableFlags(id),
        containsAll([DemoFlag.loading, DemoFlag.error, DemoFlag.longNames]),
        reason: id,
      );
      // The signed-in user always has at least the current session.
      if (slug != 'account') {
        final browse = slug == 'capsules' || slug == 'notes' || slug == 'files' || slug == 'scheduled-tasks';
        expect(
          Scenario.find(slug == 'environments' ? 'env.empty' : '$id.empty')?.route,
          browse ? '/$slug' : '/settings/$slug',
        );
      }
    }
  });

  test('inventory adaptive overlay entry points, including shared editors', () {
    // One entry per call site. Repeated kinds represent distinct operations.
    const expected = {
      'archive_page': 'Danger Danger Menu Select',
      'asset_documents': 'Dialog Danger Drawer',
      'browser_page': 'Danger',
      'capsules_page': 'Zone',
      'capsule_create': 'Dialog',
      'command_center': 'Dialog Menu',
      'document_toolbar': 'Menu Dialog Menu',
      'environments_page': 'Danger Editor Viewer Editor Danger Menu',
      'files_page': 'Drawer Popover Menu Danger Menu Select',
      'llm_fields': 'Select',
      'local_mcp': 'Editor Danger Menu Select',
      'mcp_page': 'Editor Editor Danger Menu Select',
      'notes_page': 'Danger Select Select',
      'pod_management': 'Menu Dialog Select Select Dialog Danger Dialog Danger Danger Danger Select Select',
      'pods_page': 'Danger Danger',
      'policy_page': 'Select Danger',
      'provider_dialog': 'Danger Select Select',
      'schedules_page': 'Select Zone',
      'settings_page': 'Editor Danger Danger Editor Menu',
      'skill_files': 'Menu Menu Danger Dialog Select',
      'skills_page': 'Danger Dialog Dialog Danger',
      'vault_page': 'Danger Editor Menu',
      '../editor': 'AlertDialog',
      '../settings_framework': 'Menu AlertDialog',
      '../device/updates': 'AlertDialog',
      '../files/viewer': 'Viewer',
      '../files/viewer_info': 'Drawer Dialog',
      '../chat/model_picker': 'Select',
      '../l10n/localization': 'Select',
    };
    const pages = 'lib/src/pages';
    final sources = {
      for (final f in Directory(pages).listSync().whereType<File>())
        if (f.path.endsWith('.dart')) f.uri.pathSegments.last.replaceFirst('.dart', ''),
      ...expected.keys.where((k) => k.startsWith('../')),
    }..removeAll(['home_shell', 'project_dialog', 'setup_page', 'connect_page', 'login_page']);
    final entry = RegExp(
      r'\b(?:showTR(\w+)|TR(Menu|Select|Popover|PaneTitle\.menu)|((?:showDialog|showModalBottomSheet|showMenu|showGeneralDialog))|(?:confirmSettings|SettingsDanger)(Danger|Zone))(?=\s*[<.(])',
    );
    final actual = <String, String>{};
    for (final source in sources) {
      final code = File('$pages/$source.dart').readAsStringSync().replaceAll(RegExp(r'//[^\n]*'), '');
      if (!source.startsWith('../')) {
        expect(
          code,
          isNot(matches(RegExp(r'\b(?:PageBody|TRListCard|showTRAlertDialog)\s*[<(]'))),
          reason: source,
        );
        // Note previews and their matching loading tiles are grid cards, not settings rows.
        final cards = RegExp(r'\bTRCard\s*[<(]');
        final sections = switch (source) {
          'notes_page' => code.split('class _NoteGrid '),
          'capsule_grid' => code.split('class _CapsuleGrid '),
          _ => [code],
        };
        expect(sections.first, isNot(matches(cards)), reason: source);
        if (source == 'notes_page' || source == 'capsule_grid') {
          expect(sections, hasLength(2));
          expect(cards.allMatches(sections.last), hasLength(2));
        }
        if (code.contains('Editing(')) {
          expect(code, contains('SettingsEditorController'), reason: source);
          expect(code, contains('protect(widget.session,'), reason: source);
        }
      }
      final kinds = entry
          .allMatches(code)
          .where((m) => source != '../settings_framework' || m[4] == null)
          .map((m) => m[2] == 'PaneTitle.menu' ? 'Menu' : m[1] ?? m[2] ?? m[3] ?? m[4]!);
      if (kinds.isNotEmpty) actual[source] = kinds.join(' ');
    }
    expect(actual, expected);
  });
}
