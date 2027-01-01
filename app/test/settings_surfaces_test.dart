import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

// Check the actual route tree, not just the convenience URL builders.
Iterable<(String, RouteBase)> _routes(List<RouteBase> routes, [String parent = '']) sync* {
  for (final route in routes) {
    var path = parent;
    if (route is GoRoute) {
      path = route.path.startsWith('/') ? route.path : '$parent/${route.path}';
    }
    yield (path, route);
    yield* _routes(route.routes, path);
  }
}

enum _Role { auth, shell, chat, search, collection, detail, editor, viewer, redirect }

class _Overlays extends RecursiveAstVisitor<void> {
  final kinds = <String>[];

  void _record(String name, [String? member]) {
    final kind = switch (name) {
      'TRSelect' when member == 'loading' => null, // No popup or selectable value.
      'TRMenu' || 'TRSelect' || 'TRPopover' => name.substring(2),
      'showAdaptiveEditor' => 'AdaptiveEditor',
      'TRAdaptivePanel' => 'Panel',
      'TRPaneTitle' when member == 'menu' => 'Menu',
      'retentionChoice' => 'RetentionChoice',
      'accessChoice' => 'AccessChoice',
      'confirmSettingsDanger' || 'confirmDanger' => 'Danger',
      'SettingsDangerZone' => 'Zone',
      'showDialog' || 'showModalBottomSheet' || 'showMenu' || 'showGeneralDialog' => name,
      _ when name.startsWith('showTR') => name.substring(6),
      _ => null,
    };
    if (kind != null) kinds.add(kind);
  }

  // Unresolved named constructors may parse as static method calls.
  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final target = node.target;
    if (target is SimpleIdentifier) _record(target.name, name);
    if (target is PrefixedIdentifier) _record(target.identifier.name, name);
    _record(name);
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    final ctor = node.constructorName;
    _record(ctor.type.name.lexeme, ctor.name?.name);
    super.visitInstanceCreationExpression(node);
  }
}

// Search and the regular settings navigator must expose the same drill-downs.
const _mcpParents = ['this-device', 'environments/this-device', 'vault/:secret/usage'];
final _collections = [
  'vault/:secret/usage/model',
  'environments/this-device',
  for (final prefix in _mcpParents) '$prefix/mcp',
];
final _details = [
  'vault/:secret/usage/capsules/:id/manage',
  'developer/prompts',
  'developer/prompts/system',
  'developer/prompts/:group',
  'developer/prompts/:group/:id',
  'archive/browse',
];
final _editors = [
  'connect/origin',
  'users/:id',
  'agents/instructions/global',
  'agents/:id',
  'agents/:id/preview',
  'developer/prompts/system/:id',
  'browser/new',
  'browser/profiles/:profile',
  'skills/:id',
  'mcp/:id',
  'mcp/:id/tools',
  'model/:id',
  'environments/:id',
  'account/:id',
  'vault/:secret',
  'vault/:secret/usage/model/:id',
  'vault/:secret/usage/service/:id',
  'vault/:secret/usage/service/:id/tools',
  'environments/:id/parent/:parentId',
  for (final prefix in _mcpParents) ...['$prefix/mcp/:id', '$prefix/mcp/:id/tools'],
];

void main() {
  testWidgets('settings routes include only inventoried destinations and redirects', (t) async {
    final session = AppSession();
    final router = buildRouter(session);
    addTearDown(router.dispose);
    expect(
      [
        for (final (path, route) in _routes(router.configuration.routes))
          if (route is GoRoute && path.startsWith('/settings/')) path,
      ],
      unorderedEquals([
        for (final c in SettingsCategory.values) Routes.settingsCategory(c),
        for (final c in SettingsCategory.destinations) '/settings/search/${c.slug}',
        for (final suffix in [..._collections, ..._details, ..._editors]) ...[
          '/settings/$suffix',
          '/settings/search/$suffix',
        ],
        for (final suffix in [
          'search',
          'files/manage',
          'files/browse',
          'notes/browse',
          'notes/browse/:id',
          'devices',
          'features',
          ':unknown',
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

  testWidgets('each non-settings route has exactly one surface role', (t) async {
    final router = buildRouter(AppSession());
    addTearDown(router.dispose);
    final inventory = <_Role, List<String>>{
      _Role.auth: ['/loading', '/connect', '/setup', '/login'],
      _Role.shell: ['/settings'],
      _Role.chat: ['/', '/new', '/p/:project', '/c/:id', '/search/c/:id', '/search/p/:project'],
      _Role.search: ['/search', for (final c in SettingsCategory.destinations) '/search/settings/${c.slug}'],
      _Role.collection: [
        '/notes',
        '/capsules',
        '/files',
        '/scheduled-tasks',
        for (final path in _collections) '/search/settings/$path',
      ],
      _Role.detail: [
        '/capsules/:id/manage',
        '/scheduled-tasks/:task',
        '/search/scheduled-tasks/:task',
        for (final path in _details) '/search/settings/$path',
      ],
      _Role.editor: [
        '/notes/:id',
        '/search/notes/:id',
        '/scheduled-tasks/new',
        '/scheduled-tasks/:task/edit',
        '/scheduled-tasks/:task/duplicate',
        for (final path in _editors) '/search/settings/$path',
      ],
      _Role.viewer: ['/capsules/:id', '/search/capsules/:id'],
      _Role.redirect: ['/search/settings/capsules', '/search/settings/capsules/:id'],
    };
    final roles = <String, _Role>{};
    for (final entry in inventory.entries) {
      for (final path in entry.value) {
        expect(roles[path], isNull, reason: 'Duplicate registration: $path');
        roles[path] = entry.key;
      }
    }
    final paths = <String>[];
    final shells = <RouteBase>[];
    for (final (path, route) in _routes(router.configuration.routes)) {
      if (route is! GoRoute) {
        shells.add(route);
      } else if (!path.startsWith('/settings/')) {
        paths.add(path);
        expect(route.redirectOnly, roles[path] == _Role.redirect, reason: path);
      }
    }
    expect(shells, [isA<StatefulShellRoute>()]);
    expect(paths, unorderedEquals(roles.keys));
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
      'instructions_page': 'Select Danger',
      'general_page': 'Select',
      'system_prompts_page': 'Danger Danger Danger',
      'permission_editor': 'Select Select',
      'chat_settings_page': 'Select',
      'local_server_settings': 'Select',
      'archive_page': 'Danger Menu',
      'asset_documents': 'Dialog Danger Panel',
      'browser_page': 'Viewer Danger Danger Danger',
      'capsules_page': 'Zone',
      'capsule_access': 'Menu Select Select Menu',
      'capsule_create': 'AdaptiveEditor',
      'command_center': 'Dialog Menu',
      'data_page': 'Danger Danger RetentionChoice',
      'developer_page': 'Danger',
      'document_toolbar': 'Menu Dialog Menu',
      'environments_page': 'Viewer Danger Danger',
      'files_page': 'Panel Menu Danger Menu',
      'mcp_editor': 'Select Select Select',
      'mcp_page': 'Editor Zone',
      'notes_page': 'Danger Select AccessChoice',
      'pod_management': 'Menu AdaptiveEditor AdaptiveEditor Danger Dialog Danger Danger Danger Select Select',
      'pods_page': 'Danger Viewer Danger Menu',
      'policy_page': 'Select Danger',
      'provider_options': 'Select Select',
      'provider_headers': 'Dialog Dialog', // Insert a reference or enter a new write-only value.
      'provider_dialog': 'Danger',
      'provider_models': 'Select',
      'schedules_page': 'Select Zone AccessChoice',
      'account_editor': 'Danger Dialog Select Select',
      'settings_page': 'Danger Danger Editor Menu',
      'skill_files': 'Menu Menu Danger Dialog Select',
      'skills_page': 'Danger Dialog Danger',
      'vault_page': 'Danger',
      'vault_editor': 'Select',
      '../editor': 'Dialog Drawer Danger AlertDialog',
      '../connect/settings': 'Danger Editor',
      '../connect/origin_editor': 'Danger',
      '../connect/login_invite': 'Editor',
      '../settings_framework': 'Menu Danger Danger Select Select',
      '../device/updates': 'AlertDialog AlertDialog',
      '../files/viewer': 'Viewer Menu',
      '../files/viewer_info': 'Panel',
      '../chat/model_picker': 'Select Editor Select Select',
      '../l10n/localization': 'Select',
    };
    // Keep excluded pages explicit even when they currently have no calls.
    const excluded = {
      'router': 'Dialog',
      'pages/home_shell': 'Editor Editor Danger Danger Menu Menu',
      'pages/project_dialog': 'Select Menu',
      'widgets': 'Menu', // Language selection on the first auth screen.
      'pages/setup_page': '',
      'pages/connect_page': '',
      'pages/login_page': '',
      'files/viewer_find': 'Menu',
      'chat/attachments': 'Menu',
      'chat/capsule_source_review': 'Dialog',
      'chat/chat_page': 'AlertDialog AlertDialog AlertDialog Editor Select',
      'chat/chat_setup': 'Select Panel',
      'chat/context_meter': 'Panel',
      'chat/conversation_transcript': 'Panel',
      'chat/queue_panel': 'Panel',
      'chat/model_effort': 'Select',
      'chat/edit_message': 'Dialog',
      'chat/request_card': 'Viewer',
      'chat/browser_dock': 'Viewer Dialog',
      'chat/request_approval': 'Menu',
      'chat/request_forms': 'Select',
      'chat/response_info': 'Panel',
      'chat/subagent_inspector': 'Select',
      'demo/controls': 'Select Select',
      'notifications/settings_section': 'Danger Select',
    };
    final actual = <String, String>{};
    final other = <String, String>{};
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final path = file.uri.path.replaceFirst(RegExp(r'^lib/src/'), '').replaceFirst(RegExp(r'\.dart$'), '');
      final page = path.startsWith('pages/');
      final source = page ? path.substring(6) : '../$path';
      final text = file.readAsStringSync();
      final calls = _Overlays();
      parseString(content: text, path: file.path).unit.accept(calls);
      if (excluded.containsKey(path) || (!page && !expected.containsKey(source))) {
        if (calls.kinds.isNotEmpty || excluded.containsKey(path)) other[path] = calls.kinds.join(' ');
        continue;
      }
      if (page) {
        final code = text.replaceAll(RegExp(r'//[^\n]*'), '');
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
      if (calls.kinds.isNotEmpty) actual[source] = calls.kinds.join(' ');
    }
    expect(actual, expected);
    expect(other, excluded);
  });
}
