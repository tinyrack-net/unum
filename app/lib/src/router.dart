import 'ui_policy.dart';
import 'action_roles.dart';
import 'connection_pill.dart';
import 'connect/pair_flow.dart';

import 'dart:convert';
import 'dart:math';
import 'dart:ui' show FlutterView;

import 'package:flutter/services.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'chat/chat_page.dart';
import 'pages/browser_page.dart';
import 'pages/connect_page.dart';
import 'pages/capsules_page.dart';
import 'pages/notes_page.dart';
import 'pages/files_page.dart';
import 'pages/archive_page.dart';
import 'pages/schedules_page.dart';
import 'pages/home_shell.dart';
import 'pages/login_page.dart';
import 'pages/mcp_page.dart';
import 'pages/vault_page.dart';
import 'pages/settings_page.dart';
import 'pages/environments_page.dart';
import 'pages/setup_page.dart';
import 'pages/agent_preview.dart';
import 'pages/instructions_page.dart';
import 'pages/prompts_page.dart';
import 'pages/system_prompts_page.dart';
import 'session.dart';
import 'core_client.dart' show ConnectServiceSettings;
import 'connect/origin_editor.dart';
import 'settings_framework.dart';
import 'shell_layout.dart';
import 'widgets.dart';
import 'loading.dart';
import 'overlay_history_stub.dart' if (dart.library.js_interop) 'overlay_history_web.dart';

// Mount above Router so both ordinary Back and predictive gestures reach
// this observer before the navigator or a route transition can claim them.
class KeyboardBackGuard extends StatefulWidget {
  const KeyboardBackGuard({required this.child, super.key});
  final Widget child;

  @override
  State<KeyboardBackGuard> createState() => _KeyboardBackGuardState();
}

class _KeyboardBackGuardState extends State<KeyboardBackGuard> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool get _visible => View.of(context).viewInsets.bottom > 0;

  @override
  Future<bool> didPopRoute() async {
    if (!_visible) return false;
    await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    return true;
  }

  // Claim at start, even if the IME finishes closing before commit.
  // A cancelled gesture must leave the text input alone.
  @override
  bool handleStartBackGesture(PredictiveBackEvent backEvent) => _visible;

  @override
  void handleCommitBackGesture() => SystemChannels.textInput.invokeMethod<void>('TextInput.hide');

  @override
  Widget build(BuildContext context) => widget.child;
}

// Flutter broadcasts predictive back to every observer, even when the IME
// guard claims it. Gate the transition, not the route's pop disposition:
// header actions must still reach maybePop and the normal draft guards.
class _SettingsPage extends MaterialPage<void> {
  const _SettingsPage({required super.key, required super.child});

  @override
  Route<void> createRoute(BuildContext context) => _SettingsRoute(this, View.of(context));
}

class _SettingsRoute extends PageRoute<void> with MaterialRouteTransitionMixin<void> {
  _SettingsRoute(_SettingsPage page, this.view) : super(settings: page);

  final FlutterView view;

  @override
  bool get popGestureEnabled => view.viewInsets.bottom == 0 && super.popGestureEnabled;

  @override
  bool get maintainState => true;

  @override
  Widget buildContent(BuildContext context) => (settings as _SettingsPage).child;
}

// Predictive back paints both routes at once. The shell's background sits
// behind both, so each page needs its own surface inside the transition.
MaterialPage<void> settingsPage(
  BuildContext context, {
  required LocalKey key,
  required Widget child,
  bool isIndex = false,
}) => _SettingsPage(
  key: key,
  child: ColoredBox(
    color: Theme.of(context).scaffoldBackgroundColor,
    // Settings has its own navigator, so its first route
    // has nothing to pop. Leave detail routes to the native back gesture.
    child: isIndex
        ? PopScope<void>(
            canPop: false,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) HomeShell.leaveSettings(context);
            },
            child: child,
          )
        : child,
  ),
);

class _BootLoading extends StatelessWidget {
  const _BootLoading({required this.session, required this.destination});
  final AppSession session;
  final String? destination;

  @override
  Widget build(BuildContext context) {
    if (!session.hasSession) {
      return const LoadingRegion(
        child: AuthScaffold(
          title: '',
          description: '',
          loading: true,
          fields: [LoadingField()],
          actions: [SizedBox(width: TRMeasurements.measureSm, child: LoadingField())],
        ),
      );
    }
    final path = Uri.tryParse(destination ?? '/')?.path ?? '/';
    final policy = AppUiPolicy.of(context);
    final segments = Uri.parse(path).pathSegments;
    final settings = path == Routes.settings || path.startsWith('${Routes.settings}/');
    return TRSurface.page(
      child: TRAppShell(
        chrome: settings ? TRAppShellChrome.standalone : TRAppShellChrome.app,
        breakpoint: policy.shellBreakpoint,
        sidebarWidth: policy.sidebarWidth,
        layout: TRAppShellLayout.sidebarFirst,
        sidebar: TRAppShellSidebar(
          width: TRMeasurements.sidebarCompactWidth,
          muted: true,
          scroll: false,
          child: Column(
            children: [
              const Expanded(child: SidebarLoading()),
              Padding(
                padding: ShellLayout.sidebarFooter,
                child: TRNavigationRow(
                  leading: const Icon(LucideIcons.settings),
                  label: Text(context.l10n.settingsTitle),
                ),
              ),
            ],
          ),
        ),
        main: TRAppShellMain(
          viewportLabel: context.l10n.homeContent,
          child: settings
              ? LoadingRegion(
                  child: SettingsShell(
                    session: session,
                    location: path,
                    child: SettingsPage(
                      pattern: const Information(),
                      heading: switch (SettingsCategory.parse(segments.elementAtOrNull(1))) {
                        final category? when segments.length == 2 => SettingsHeading.category(category),
                        final category? => SettingsHeading.secondary(category.label(context.l10n)),
                        null => SettingsHeading.secondary(context.l10n.settingsTitle),
                      },
                      children: const [
                        TRSettingsForm(children: [LoadingLine(.4), LoadingLine(.72), LoadingField()]),
                      ],
                    ),
                  ),
                )
              : ChatBootLoading(conversation: path.startsWith('/c/')),
        ),
      ),
    );
  }
}

/// URL scheme. Every screen has an address, so the browser history, reload
/// and deep links work on the web, and Android Back follows the same stack.
///
/// * `/` main chat, `/new` new chat, `/c/<id>` a conversation (global or in a project)
/// * `/p/<id>` new chat in a project
/// * `/notes`, `/capsules`, `/files`, `/scheduled-tasks` and their detail pages
/// * `/settings` category list (phones) or the first category (wide)
/// * `/settings/<category>`
/// * `/connect`, `/setup`, `/login` before sign-in
abstract final class Routes {
  static const home = '/';
  static const chat = '/new';
  static const search = '/search';
  static String conversation(String id) => '/c/$id';
  static String project(String id) => '/p/$id';
  static const notes = '/notes';
  static const capsules = '/capsules';
  static String capsule(String id) => '$capsules/${Uri.encodeComponent(id)}';
  static String capsuleManage(String id) => '${capsule(id)}/manage';
  static const files = '/files';
  static const schedules = '/scheduled-tasks';
  static const settings = '/settings';
  static const settingsSearch = '$settings/search';
  static String viewer(SettingsCategory category) => switch (category) {
    SettingsCategory.notes => notes,
    SettingsCategory.capsules => capsules,
    SettingsCategory.files => files,
    SettingsCategory.scheduledTasks => schedules,
    _ => detail(category, 'browse'),
  };
  // A drill-down belongs to the page that opened it, including when that
  // page is itself a search result or a cross-reference. The global search
  // navigator is pushed over the shell; keep that imperative stack intact.
  static String child(BuildContext context, String suffix) =>
      '${GoRouterState.of(context).matchedLocation}/$suffix';

  static void openChild(BuildContext context, String suffix) {
    final path = child(context, suffix);
    if (path.startsWith('$search/')) {
      context.push<void>(path);
    } else {
      context.go(path);
    }
  }

  // Creation and rename replace the editor, not the stack underneath it.
  static void replaceLeaf(BuildContext context, String suffix) {
    final path = GoRouterState.of(context).matchedLocation;
    final next = '${path.substring(0, path.lastIndexOf('/'))}/$suffix';
    if (path.startsWith('$search/')) {
      context.pushReplacement(next);
    } else {
      context.go(next);
    }
  }

  static String settingsCategory(SettingsCategory c) => '/settings/${c.slug}';
  // Preserve public flat URLs while stacking child pages over their parent in settings.
  static String settingsEntry(SettingsCategory c) => switch (c.parent) {
    null => settingsCategory(c),
    final parent => '${settingsCategory(parent)}/${_childPath(c)}',
  };
  static String _childPath(SettingsCategory c) =>
      c == SettingsCategory.instructions ? 'instructions/global' : c.slug;
  static String detail(SettingsCategory category, String id) =>
      '${settingsCategory(category)}/${Uri.encodeComponent(id)}';
  static String agentPreview(String id) => '${detail(SettingsCategory.agents, id)}/preview';
  static String get prompts => detail(SettingsCategory.developer, 'prompts');
  static String get systemPrompts => '$prompts/system';
  static String systemPrompt(String id) => '$systemPrompts/${Uri.encodeComponent(id)}';
  static String promptGroup(String group) => '$prompts/${Uri.encodeComponent(group)}';
  static String promptReference(String group, String id) =>
      '${promptGroup(group)}/${Uri.encodeComponent(id)}';
  static String get browserNew => detail(SettingsCategory.browser, 'new');
  static String browserProfile(String id) =>
      '${settingsCategory(SettingsCategory.browser)}/profiles/${Uri.encodeComponent(id)}';
  static String skill(String id) => detail(SettingsCategory.skills, id);
  static String note(String id, String? project) =>
      Uri.parse('$notes/${Uri.encodeComponent(id)}')
          .replace(queryParameters: project == null ? null : {'project': project})
          .toString();
  static String schedule(String id) => '$schedules/${Uri.encodeComponent(id)}';
  static const connect = '/connect';
  static const setup = '/setup';
  static const login = '/login';
  static const loading = '/loading';
}

// Every full-screen drill-down must be a child of its visible parent.
// This builds the same stack on cold links, reload and in-app navigation.
GoRoute _detail(
  AppSession session,
  String path,
  Widget Function(GoRouterState) build, {
  SettingsDraft? draft,
  GoRouterRedirect? redirect,
  List<RouteBase> routes = const [],
}) => GoRoute(
  path: path,
  redirect: redirect,
  onExit: draft == null ? null : (_, _) => session.settingsExits.check(draft),
  routes: routes,
  pageBuilder: (context, state) => settingsPage(
    context,
    // A search can open another instance of the current capsule.
    key: state.extra is CapsuleLaunch ? state.pageKey : ValueKey(state.matchedLocation),
    child: state.uri.path.startsWith('${Routes.search}/')
        ? TRSurface.page(child: SafeArea(child: build(state)))
        : build(state),
  ),
);

GoRoute _capsuleDetail(AppSession session, String path) => _detail(
  session,
  path,
  (s) => CapsulesSettings(
    session: session,
    name: s.pathParameters['id'],
    leading: const SettingsUp(),
    launch: s.extra is CapsuleLaunch ? s.extra as CapsuleLaunch : null,
  ),
);

List<GoRoute> _libraryRoutes(AppSession session) => [
  GoRoute(
    path: Routes.notes,
    pageBuilder: (_, state) => NoTransitionPage(
      key: state.pageKey,
      child: NotesPage(
        session: session,
        leading: HomeShell.menuButton,
        viewer: true,
        autofocus: state.extra == true,
      ),
    ),
    routes: [
      _detail(
        session,
        ':id',
        (s) => NotesPage(
          session: session,
          id: s.pathParameters['id'],
          project: s.uri.queryParameters['project'],
          leading: const SettingsUp(),
        ),
        draft: SettingsDraft.note,
      ),
    ],
  ),
  GoRoute(
    path: Routes.capsules,
    pageBuilder: (_, state) => NoTransitionPage(
      key: state.pageKey,
      child: CapsulesSettings(session: session, leading: HomeShell.menuButton),
    ),
    routes: [
      for (final path in [':id', ':id/manage']) _capsuleDetail(session, path),
    ],
  ),
  GoRoute(
    path: Routes.files,
    pageBuilder: (_, state) => NoTransitionPage(
      key: state.pageKey,
      child: FilesSettings(
        session: session,
        leading: HomeShell.menuButton,
        viewer: true,
        autofocus: state.extra == true,
      ),
    ),
  ),
  GoRoute(
    path: Routes.schedules,
    pageBuilder: (_, state) => NoTransitionPage(
      key: state.pageKey,
      child: SchedulesPage(session: session, leading: HomeShell.menuButton, viewer: true),
    ),
    routes: [
      _detail(
        session,
        'new',
        (_) => SchedulesPage(session: session, editor: ScheduleEditor.create, leading: const SettingsUp()),
        draft: SettingsDraft.schedule,
      ),
      _detail(
        session,
        ':task',
        (s) => SchedulesPage(session: session, id: s.pathParameters['task'], leading: const SettingsUp()),
        routes: [
          for (final mode in [ScheduleEditor.edit, ScheduleEditor.duplicate])
            _detail(
              session,
              mode.name,
              (s) => SchedulesPage(
                session: session,
                id: s.pathParameters['task'],
                editor: mode,
                leading: const SettingsUp(),
              ),
              draft: SettingsDraft.schedule,
            ),
        ],
      ),
    ],
  ),
];

List<GoRoute> _legacyCapsules(String prefix) => [
  GoRoute(path: '${prefix}capsules', redirect: (_, _) => Routes.capsules),
  GoRoute(path: '${prefix}capsules/:id', redirect: (_, s) => Routes.capsuleManage(s.pathParameters['id']!)),
];

GoRoute _agentEditor(AppSession session) => _detail(
  session,
  ':id',
  (s) => InstructionsPage(
    session: session,
    id: s.pathParameters['id'],
    copyId: s.uri.queryParameters['copy'],
    leading: const SettingsUp(),
  ),
  draft: SettingsDraft.instructions,
  routes: [
    _detail(
      session,
      'preview',
      (s) => AgentPreviewPage(session: session, id: s.pathParameters['id']!, leading: const SettingsUp()),
      redirect: (_, s) =>
          !session.developerActive || s.pathParameters['id'] == 'new' ? Routes.settings : null,
    ),
  ],
);

GoRoute _mcpDetail(AppSession session, String path) => _detail(
  session,
  path,
  (s) => McpPage(session: session, id: s.pathParameters['id']!),
  draft: SettingsDraft.mcp,
  routes: [_detail(session, 'tools', (s) => McpToolsPage(session: session, id: s.pathParameters['id']!))],
);

GoRoute _categoryRoute(
  AppSession session,
  SettingsCategory category, {
  String prefix = '',
  bool linked = false,
}) {
  // Preserve project scope and escaped IDs on pre-library bookmarks.
  GoRoute legacy(String path) => GoRoute(
    path: path,
    redirect: (_, state) {
      final suffix = state.uri.pathSegments.skip(path.startsWith('browse') ? 3 : 2);
      return state.uri.replace(pathSegments: ['', category.slug, ...suffix]).toString();
    },
  );
  return GoRoute(
    path: '$prefix${category.slug}',
    onExit: switch (category) {
      SettingsCategory.thisDevice => (_, _) => session.settingsExits.check(SettingsDraft.server),
      SettingsCategory.policy => (_, _) => session.settingsExits.check(SettingsDraft.permissions),
      SettingsCategory.instructions => (_, _) => session.settingsExits.check(SettingsDraft.instructions),
      _ => null,
    },
    pageBuilder: (context, state) {
      Widget page = SettingsCategoryPage(session: session, category: category, linked: linked);
      if (state.uri.fragment.isNotEmpty && state.uri.path == state.matchedLocation) {
        page = SettingsTarget(section: state.uri.fragment, child: page);
      }
      if (state.matchedLocation.startsWith('${Routes.search}/')) {
        page = TRSurface.page(child: SafeArea(child: page));
      }
      return settingsPage(context, key: ValueKey(state.matchedLocation), child: page);
    },
    routes: switch (category) {
      SettingsCategory.agents => [
        for (final child in SettingsCategory.destinations.where((c) => c.parent == category))
          _detail(
            session,
            Routes._childPath(child),
            (_) => SettingsCategoryPage(session: session, category: child),
            draft: child == SettingsCategory.instructions ? SettingsDraft.instructions : null,
          ),
        _agentEditor(session),
      ],
      SettingsCategory.connect => [
        _detail(
          session,
          'origin',
          (s) => ConnectOriginEditor(
            session: session,
            reviewed: s.extra is ConnectServiceSettings ? s.extra as ConnectServiceSettings : null,
          ),
          redirect: (_, state) => state.extra is ConnectServiceSettings
              ? null
              : Routes.settingsCategory(SettingsCategory.connect),
          draft: SettingsDraft.connectOrigin,
        ),
      ],
      SettingsCategory.model => [
        _detail(
          session,
          ':id',
          (s) => ProviderSettingsPage(
            session: session,
            id: s.pathParameters['id']!,
            leading: const SettingsUp(),
          ),
          draft: SettingsDraft.provider,
        ),
      ],
      SettingsCategory.thisDevice => [_categoryRoute(session, SettingsCategory.mcp, linked: true)],
      SettingsCategory.environments => [
        _categoryRoute(session, SettingsCategory.thisDevice, linked: true),
        _detail(
          session,
          ':id',
          (s) => EnvironmentSettingsPage(
            session: session,
            id: s.pathParameters['id']!,
            leading: const SettingsUp(),
          ),
          draft: SettingsDraft.environment,
          routes: [
            _detail(
              session,
              'parent/:parentId',
              (s) => EnvironmentSettingsPage(
                session: session,
                id: s.pathParameters['parentId']!,
                leading: const SettingsUp(),
                parent: true,
              ),
              draft: SettingsDraft.parentEnvironment,
            ),
          ],
        ),
      ],
      SettingsCategory.account || SettingsCategory.users => [
        _detail(
          session,
          ':id',
          (s) => AccountSettingsPage(
            session: session,
            management: category == SettingsCategory.users,
            id: s.pathParameters['id']!,
            leading: const SettingsUp(),
          ),
          draft: SettingsDraft.account,
        ),
      ],
      SettingsCategory.vault => [
        _detail(
          session,
          ':secret',
          (s) => VaultDetailPage(session: session, id: s.pathParameters['secret']!),
          draft: SettingsDraft.vault,
          routes: [
            _capsuleDetail(session, 'usage/capsules/:id/manage'),
            _categoryRoute(session, SettingsCategory.model, prefix: 'usage/', linked: true),
            // A resolved service skips the list. An ambiguous service opens it.
            _mcpDetail(session, 'usage/service/:id'),
            _categoryRoute(session, SettingsCategory.mcp, prefix: 'usage/', linked: true),
          ],
        ),
      ],
      SettingsCategory.developer => [
        _detail(
          session,
          'prompts',
          (_) => PromptsPage(session: session, leading: const SettingsUp()),
          routes: [
            // Before the group parameter, which would match it as well.
            _detail(
              session,
              'system',
              (_) => SystemPromptsPage(session: session, leading: const SettingsUp()),
              routes: [
                _detail(
                  session,
                  ':id',
                  (s) => PromptEditor(
                    session: session,
                    id: s.pathParameters['id']!,
                    leading: const SettingsUp(),
                  ),
                  draft: SettingsDraft.prompt,
                ),
              ],
            ),
            _detail(
              session,
              ':group',
              (s) => PromptGroupPage(
                session: session,
                id: s.pathParameters['group']!,
                leading: const SettingsUp(),
              ),
              routes: [
                _detail(
                  session,
                  ':id',
                  (s) => PromptReferencePage(
                    session: session,
                    group: s.pathParameters['group']!,
                    id: s.pathParameters['id']!,
                    leading: const SettingsUp(),
                  ),
                ),
              ],
            ),
          ],
        ),
      ],
      SettingsCategory.browser => [
        _detail(
          session,
          'new',
          (_) => BrowserSettings(session: session, creating: true, leading: const SettingsUp()),
          draft: SettingsDraft.browserProfile,
        ),
        _detail(
          session,
          'profiles/:profile',
          (s) => BrowserSettings(
            session: session,
            profile: s.pathParameters['profile']!,
            leading: const SettingsUp(),
          ),
          draft: SettingsDraft.browserProfile,
        ),
      ],
      SettingsCategory.skills => [
        _detail(
          session,
          ':id',
          (s) => SkillEditorPage(session: session, id: s.pathParameters['id']!),
          draft: SettingsDraft.skill,
        ),
      ],
      SettingsCategory.mcp => [_mcpDetail(session, ':id')],
      SettingsCategory.files || SettingsCategory.notes || SettingsCategory.scheduledTasks when linked => [],
      SettingsCategory.files => [legacy('browse'), GoRoute(path: 'manage', redirect: (_, _) => Routes.files)],
      SettingsCategory.notes => [legacy('browse'), legacy('browse/:id'), legacy(':id')],
      SettingsCategory.scheduledTasks => [
        legacy('browse'),
        legacy(':task'),
        legacy(':task/edit'),
        legacy(':task/duplicate'),
      ],
      SettingsCategory.archive => [
        _detail(
          session,
          'browse',
          (s) => ArchiveSettings(
            session: session,
            leading: const SettingsUp(),
            viewer: true,
            autofocus: s.extra == true,
          ),
        ),
      ],
      _ => [],
    },
  );
}

GoRouter buildRouter(AppSession session, {PairFlow? pairFlow}) {
  final chatKey = GlobalKey<NavigatorState>(debugLabel: 'chat');
  final settingsKey = GlobalKey<NavigatorState>(debugLabel: 'settings');
  // go_router already dispatches Back to the active navigator. Also keep
  // each shell's parent route aware of its child's pop capability, so a
  // root modal closing cannot tell Android the entire app is at its root.
  Widget shellNavigator(GlobalKey<NavigatorState> key, Widget child, {bool enabled = true}) =>
      NavigatorPopHandler<Object?>(
        enabled: enabled,
        onPopWithResult: (result) => key.currentState?.maybePop(result),
        child: child,
      );

  return GoRouter(
    observers: overlayHistory(),
    refreshListenable: session,
    extraCodec: RouteExtras(),
    initialLocation: session.initialRoute ?? Routes.home,
    overridePlatformDefaultLocation: session.initialRoute != null,
    redirect: (context, state) {
      final uri = state.uri;
      final path = uri.path;
      const boot = {Routes.loading, Routes.connect, Routes.setup, Routes.login};
      final target = switch (session.stage) {
        AppStage.loading || AppStage.unreachable => Routes.loading,
        AppStage.connect => Routes.connect,
        AppStage.setup => Routes.setup,
        AppStage.login => Routes.login,
        AppStage.ready => null,
      };
      if (target != null) {
        if (path == target) return null;
        // Remember where the user was going (a deep link, a reload) and keep
        // the query (?setup_code=...) for the boot screen.
        final from = boot.contains(path) ? uri.queryParameters['from'] : uri.toString();
        return uri
            .replace(
              path: target,
              queryParameters: {
                ...Map.of(uri.queryParameters)..remove('from'),
                if (from != null && from != Routes.home) 'from': from,
              },
            )
            .toString();
      }
      final developer = Routes.settingsCategory(SettingsCategory.developer);
      if (!session.developer &&
          [
            developer,
            '${Routes.search}$developer',
            '${Routes.settingsSearch}/${SettingsCategory.developer.slug}',
          ].any((p) => path == p || path.startsWith('$p/'))) {
        return Routes.settings;
      }
      // Signed in: the one-time setup parameters have done their job; drop
      // them so they do not linger in the address bar or the history.
      const oneTime = {'setup_code', 'password'};
      if (!boot.contains(path)) {
        if (!uri.queryParameters.keys.any(oneTime.contains)) return null;
        final rest = Map.of(uri.queryParameters)..removeWhere((k, _) => oneTime.contains(k));
        return Uri(path: path, queryParameters: rest.isEmpty ? null : rest).toString();
      }
      final from = uri.queryParameters['from'];
      return from != null &&
              from.startsWith('/') &&
              !Uri.parse(from).hasAuthority &&
              !boot.contains(Uri.parse(from).path)
          ? from
          : Routes.home;
    },
    routes: [
      GoRoute(
        path: Routes.home,
        redirect: (_, _) {
          // Wait for the first sidebar snapshot. Never redirect an explicit
          // new chat or a deep link when a later refresh arrives.
          final rows = session.conversations;
          if (rows == null && session.conversationError == null) return null;
          final main = rows?.where((c) => c.isMain).firstOrNull;
          return main == null ? Routes.chat : Routes.conversation(main.id);
        },
        builder: (_, _) => _BootLoading(session: session, destination: Routes.home),
      ),
      GoRoute(
        path: Routes.loading,
        pageBuilder: (context, state) => NoTransitionPage(
          child: ListenableBuilder(
            listenable: session,
            builder: (context, _) =>
                _BootLoading(session: session, destination: state.uri.queryParameters['from']),
          ),
        ),
      ),
      GoRoute(
        path: Routes.connect,
        pageBuilder: (context, state) => NoTransitionPage(
          child: ConnectPage(
            initialUrl: session.config?.baseUrl,
            error: session.error,
            onConnect: session.connect,
            onPair: nativePairFlow(pairFlow),
            onLocal: session.device.server?.bundled == true ? session.startLocal : null,
          ),
        ),
      ),
      GoRoute(
        path: Routes.setup,
        pageBuilder: (context, state) => NoTransitionPage(
          child: SetupPage(
            config: session.config!,
            status: session.status!,
            onDone: session.signedIn,
            setupTicket: session.setupTicket,
            localCode: session.config!.local ? session.device.server?.setupCode : null,
            onChangeServer: session.canChangeServer ? session.changeServer : null,
          ),
        ),
      ),
      GoRoute(
        path: Routes.login,
        pageBuilder: (context, state) => NoTransitionPage(
          // Approval, cancellation and exchange errors share the same route.
          child: ListenableBuilder(
            listenable: session,
            builder: (context, _) {
              if (session.stage != AppStage.login) return const SizedBox.shrink();
              return LoginPage(
                config: session.config!,
                status: session.status!,
                onSignedIn: session.signedIn,
                onOidc: session.signInOidc,
                onCancel: session.cancelOidc,
                confirmation: session.confirmation,
                signedOut: session.signedOut,
                oidcError: session.error,
                onChangeServer: session.canChangeServer ? session.changeServer : null,
              );
            },
          ),
        ),
      ),
      GoRoute(
        path: Routes.search,
        pageBuilder: (context, state) =>
            settingsPage(context, key: state.pageKey, child: searchPage(session, state.extra)),
        // Results are children of search, not a second copy of the stateful shell.
        routes: [
          _detail(
            session,
            'c/:id',
            (s) => ChatPage(
              session: session,
              conversationId: s.pathParameters['id'],
              fromSearch: true,
              searchIndex: int.tryParse(s.uri.queryParameters['match'] ?? ''),
            ),
          ),
          _detail(
            session,
            'p/:project',
            (s) => ChatPage(
              session: session,
              conversationId: null,
              fromSearch: true,
              projectId: s.pathParameters['project'],
            ),
          ),
          _detail(
            session,
            'notes/:id',
            (s) => NotesPage(
              session: session,
              id: s.pathParameters['id'],
              project: s.uri.queryParameters['project'],
              leading: const SettingsUp(),
            ),
            draft: SettingsDraft.note,
          ),
          _detail(
            session,
            'scheduled-tasks/:task',
            (s) => SchedulesPage(session: session, id: s.pathParameters['task'], leading: const SettingsUp()),
          ),
          _capsuleDetail(session, 'capsules/:id'),
          ..._legacyCapsules('settings/'),
          for (final c in SettingsCategory.destinations)
            _categoryRoute(session, c, prefix: 'settings/', linked: true),
        ],
      ),
      StatefulShellRoute(
        pageBuilder: (context, state, shell) => NoTransitionPage(child: shell),
        // Keep the chat navigator and its entire chrome mounted behind settings.
        navigatorContainerBuilder: (context, shell, children) {
          final inSettings = shell.currentIndex == 1;
          final location = GoRouterState.of(context).uri.path;
          return HomeShell(
            session: session,
            location: location,
            settings: inSettings
                ? SettingsShell(
                    session: session,
                    location: location,
                    child: shellNavigator(settingsKey, children.last),
                  )
                : null,
            child: shellNavigator(chatKey, children.first, enabled: !inSettings),
          );
        },
        branches: [
          StatefulShellBranch(
            navigatorKey: chatKey,
            routes: [
              GoRoute(
                path: Routes.chat,
                pageBuilder: (context, state) => NoTransitionPage(
                  key: const ValueKey('chat'),
                  child: ChatPage(session: session, conversationId: null),
                ),
              ),
              GoRoute(
                path: '/p/:project',
                pageBuilder: (context, state) => NoTransitionPage(
                  key: const ValueKey('chat'),
                  child: ChatPage(
                    session: session,
                    conversationId: null,
                    projectId: state.pathParameters['project'],
                  ),
                ),
              ),
              GoRoute(
                path: '/c/:id',
                pageBuilder: (context, state) => NoTransitionPage(
                  // One chat page for every conversation: switching reuses the
                  // socket and keeps the composer draft.
                  key: const ValueKey('chat'),
                  child: ChatPage(
                    session: session,
                    conversationId: state.pathParameters['id'],
                    searchIndex: int.tryParse(state.uri.queryParameters['match'] ?? ''),
                  ),
                ),
              ),
              ..._libraryRoutes(session),
            ],
          ),
          StatefulShellBranch(
            navigatorKey: settingsKey,
            routes: [
              GoRoute(
                path: Routes.settings,
                pageBuilder: (context, state) => settingsPage(
                  context,
                  key: const ValueKey('settings-index'),
                  isIndex: true,
                  child: SettingsIndexPage(session: session),
                ),
                routes: [
                  GoRoute(
                    path: 'search',
                    pageBuilder: (context, state) => settingsPage(
                      context,
                      key: state.pageKey,
                      child: SettingsSearchPage(session: session),
                    ),
                    routes: [
                      for (final c in SettingsCategory.destinations) _categoryRoute(session, c, linked: true),
                    ],
                  ),
                  ..._legacyCapsules(''),
                  for (final c in SettingsCategory.destinations) _categoryRoute(session, c),
                  GoRoute(
                    path: 'devices',
                    redirect: (_, _) => Routes.settingsCategory(SettingsCategory.account),
                  ),
                  GoRoute(
                    path: 'features',
                    redirect: (_, _) => Routes.settingsCategory(SettingsCategory.notes),
                  ),
                  GoRoute(path: ':unknown', redirect: (_, _) => Routes.settings),
                ],
              ),
            ],
          ),
        ],
      ),
    ],
  );
}

/// Keep the router, focus history, drafts and scroll positions mounted.
class RecoveryLayer extends StatefulWidget {
  const RecoveryLayer({required this.session, required this.child, this.navigatorKey, super.key});
  final AppSession session;
  final Widget child;
  final GlobalKey<NavigatorState>? navigatorKey;

  @override
  State<RecoveryLayer> createState() => _RecoveryLayerState();
}

class _RecoveryLayerState extends State<RecoveryLayer> {
  bool _detailsOpen = false;

  Future<void> _details() async {
    if (_detailsOpen) return;
    final session = widget.session;
    final nav = widget.navigatorKey?.currentState?.overlay?.context ?? context;
    setState(() => _detailsOpen = true);
    try {
      await showTRDialog<void>(
        context: nav,
        builder: (dialog) => ListenableBuilder(
          listenable: session.recovery,
          builder: (context, _) {
            final l = context.l10n;
            final recovery = session.recovery;
            final origin = Uri.tryParse(session.config?.baseUrl ?? '');
            final saved = session.hasSession;
            return TRDialog(
              title: Text(l.outageDetails),
              content: TRFlowColumn.fields(
                children: [
                  if (origin != null &&
                      (origin.scheme == 'http' || origin.scheme == 'https') &&
                      origin.host.isNotEmpty)
                    TRText(origin.origin),
                  TRText(
                    !recovery.interrupted
                        ? l.connectionRestored
                        : recovery.busy || !recovery.active
                        ? l.connectionReconnecting
                        : l.outageRetry(recovery.seconds),
                  ),
                  if (recovery.interrupted) ...[
                    if (saved) TRText(l.outageSaved),
                    if (session.error case final message?) TRText(message),
                    if (!saved && session.canChangeServer)
                      TRButton(
                        appearance: AppAction.auxiliary,
                        onPressed: () {
                          Navigator.pop(dialog);
                          session.changeServer();
                        },
                        child: Text(l.authChangeServer),
                      ),
                  ],
                ],
              ),
              actions: TRButton(
                onPressed: () {
                  Navigator.pop(dialog);
                  if (recovery.interrupted && !recovery.busy) recovery.retryAll();
                },
                child: Text(recovery.interrupted && !recovery.busy ? l.routerRetry : l.windowClose),
              ),
            );
          },
        ),
      );
    } finally {
      if (mounted) setState(() => _detailsOpen = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final recovery = session.recovery;
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: TRLayoutGap.pageInset)
                  .copyWith(top: TRPaneHeader.restingHeightOf(context) + ShellLayout.statusGap),
              child: Offstage(
                offstage: _detailsOpen,
                child: ListenableBuilder(
                  listenable: recovery,
                  builder: (context, _) => ConnectionPill(
                    offline:
                        session.stage == AppStage.unreachable ||
                        (session.stage == AppStage.ready && recovery.interrupted),
                    onRetry: recovery.retryAll,
                    onDetails: _details,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// The router encodes and restores `extra` on every session update. Without this
/// a launch was dropped, which replaced the opening capsule with its details.
///
/// Only a token enters browser history. A reload forgets the launch, so an old
/// entry can never start a capsule.
class RouteExtras extends Codec<Object?, Object?> {
  final _launches = <String, CapsuleLaunch>{};
  final _tokens = Expando<String>();
  final _run = Random.secure().nextInt(1 << 30);

  @override
  late final Converter<Object?, Object?> encoder = _ExtraConverter((extra) {
    if (extra is CapsuleLaunch) {
      final token = _tokens[extra] ??= '$_run.${_launches.length}';
      _launches[token] = extra;
      return {'launch': token};
    }
    try {
      return jsonEncode(extra);
    } on JsonUnsupportedObjectError {
      return null;
    }
  });

  @override
  late final Converter<Object?, Object?> decoder = _ExtraConverter(
    (saved) => switch (saved) {
      {'launch': final String token} => _launches[token],
      final String json => jsonDecode(json),
      _ => null,
    },
  );
}

class _ExtraConverter extends Converter<Object?, Object?> {
  const _ExtraConverter(this._convert);
  final Object? Function(Object?) _convert;
  @override
  Object? convert(Object? input) => _convert(input);
}

// An explicit user click, never a URL flag or a restored deep link.
class CapsuleLaunch {
  CapsuleLaunch(this.id, this.revision);
  final String id;
  final int? revision;
  bool consumed = false;
}
