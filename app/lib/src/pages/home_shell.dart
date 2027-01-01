import '../product_layout.dart' show AppGap;
import '../collection_viewport.dart';
import '../command_lane.dart';
import '../action_roles.dart';
import '../shell_layout.dart';
import '../control_sizes.dart';
import '../ui_policy.dart';
import '../live_resources.dart';
import '../queries.dart';
import '../device/window_frame.dart';
import '../device/window_menu.dart';

import 'dart:async';

import 'dart:math' show pi;

import 'package:flutter/rendering.dart' show RenderSliverList;
import 'package:flutter/services.dart'
    show HapticFeedback, HardwareKeyboard, KeyEvent, KeyDownEvent, KeyRepeatEvent, LogicalKeyboardKey;
import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../editor.dart';
import '../files/viewer.dart' show viewFile, FileSource;
import '../overlay_history_stub.dart' if (dart.library.js_interop) '../overlay_history_web.dart';
import '../router.dart';
import '../loading.dart';
import '../text_roles.dart';
import '../widgets.dart';
import '../l10n/localization.dart';
import '../session.dart';
import 'project_dialog.dart';
import 'settings_page.dart';
import 'sidebar_anchor.dart';

part 'command_center.dart';

/// A visible workspace panel owns horizontal gestures, even if it was
/// opened on a wide layout before the shell switched to a drawer.
class DrawerSwipeBlock extends StatefulWidget {
  const DrawerSwipeBlock({required this.child, super.key});
  final Widget child;

  @override
  State<DrawerSwipeBlock> createState() => _DrawerSwipeBlockState();
}

class _DrawerSwipeBlockState extends State<DrawerSwipeBlock> {
  _HomeShellState? _owner;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = (ModalRoute.isCurrentOf(context) ?? true) && TickerMode.valuesOf(context).enabled;
    // Layout and route transitions can reparent the panel. Update the shell
    // only after the final tree for this frame is known.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final next = visible ? context.findAncestorStateOfType<_HomeShellState>() : null;
      if (next == _owner) return;
      _owner?._blockSwipe(this, false);
      _owner = next;
      _owner?._blockSwipe(this, true);
    });
  }

  @override
  void dispose() {
    final owner = _owner;
    if (owner != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => owner._blockSwipe(this, false));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Signed-in chrome: the main sidebar (new chat, conversations, settings at
/// the bottom) beside the routed content. On phones the sidebar is a drawer
/// opened by [menuButton] or a rightward swipe.
class HomeShell extends StatefulWidget {
  const HomeShell({
    required this.session,
    required this.location,
    required this.child,
    this.settings,
    super.key,
  });

  final AppSession session;
  final String location;
  final Widget child;
  final Widget? settings;

  static VoidCallback bindChat(BuildContext context, ChatCommands commands) {
    final shell = context.findAncestorStateOfType<_HomeShellState>();
    shell?._chats.add(commands);
    return () => shell?._chats.remove(commands);
  }

  static void search(BuildContext context) =>
      context.findAncestorStateOfType<_HomeShellState>()?._showCenter();

  static void leaveSettings(BuildContext context) {
    final shell = context.findAncestorStateOfType<_HomeShellState>();
    context.go(shell?._returnLocation ?? Routes.chat);
  }

  // A pending chat creation or branch may finish behind settings. Update
  // where Back leads without taking the user out of settings.
  static void openConversation(BuildContext context, String id) {
    final shell = context.findAncestorStateOfType<_HomeShellState>();
    final location = Routes.conversation(id);
    if (shell != null && shell.widget.location.startsWith(Routes.settings)) {
      shell._returnLocation = location;
      shell._trackOpenChat();
    } else {
      context.go(location);
    }
  }

  /// Opens the phone drawer or toggles the desktop sidebar.
  static Widget _toggle(BuildContext context) =>
      TRAppShellSidebarToggle(icon: const Icon(LucideIcons.panelLeft), label: context.l10n.homeToggleSidebar);

  static Widget get menuButton => Builder(
    builder: (context) {
      final shell = context.findAncestorStateOfType<_HomeShellState>();
      if (WindowPane.integrated(context) && shell != null) {
        return ListenableBuilder(
          listenable: shell._shell,
          builder: (context, _) {
            if (shell._shell.sidebarMode == TRAppShellSidebarMode.expanded) return const SizedBox.shrink();
            return WindowPane.leading(_toggle(context), paneWidth: MediaQuery.sizeOf(context).width);
          },
        );
      }
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TRAppShellTrigger(icon: const Icon(LucideIcons.menu), label: context.l10n.homeOpenNavigation),
          _toggle(context),
        ],
      );
    },
  );

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> with LiveResources, CommandLane {
  int _navigation = 0;
  final _chats = <ChatCommands>{};
  WindowMenuController? _windowMenu;
  late final WindowCommands _readMenu = _windowCommands;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final menu = WindowMenuScope.of(context);
    if (menu == _windowMenu) return;
    _unbindMenu();
    _windowMenu = menu;
    menu?.read = _readMenu;
  }

  void _unbindMenu() {
    if (_windowMenu?.read == _readMenu) _windowMenu?.read = null;
  }

  final _shell = TRAppShellController();
  final _swipeBlocks = <_DrawerSwipeBlockState>{};

  void _blockSwipe(_DrawerSwipeBlockState panel, bool active) {
    final wasEmpty = _swipeBlocks.isEmpty;
    if (active) {
      _swipeBlocks.add(panel);
    } else {
      _swipeBlocks.remove(panel);
    }
    if (mounted && wasEmpty != _swipeBlocks.isEmpty) setState(() {});
  }

  // The drawer route is disposed between visits. Keep list and fold state here.
  final _sidebarStorage = PageStorageBucket();
  // Row elements can be recycled at any scroll offset, including the selected
  // folder. Keep expansion with the drawer, not the visible project headers.
  final _expandedProjects = <String>{};
  // A mobile drawer lives on a separate route. Rebuilding the shell alone
  // does not notify the open drawer when a cached folder is toggled.
  final _folderChanges = ValueNotifier(0);
  final _directory = _SidebarDirectory();
  (String, String)? _lastSelection;

  void _selectFolder(String location, String? id) {
    if (id == null) {
      _lastSelection = null;
      return;
    }
    if (_lastSelection == (location, id)) return;
    _lastSelection = (location, id);
    if (_expandedProjects.add(id)) unawaited(_loadFolder(id));
  }

  Future<void> _loadFolder(String id) async {
    final session = widget.session;
    try {
      await session.expandProject(id);
    } on ApiException catch (e) {
      if (!mounted || widget.session != session || !_expandedProjects.contains(id)) return;
      _expandedProjects.remove(id);
      _folderChanges.value++;
      TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
    }
  }

  void _toggleFolder(String id) {
    if (_expandedProjects.contains(id)) {
      _expandedProjects.remove(id);
      _folderChanges.value++;
      widget.session.collapseProject(id);
    } else {
      _expandedProjects.add(id);
      _folderChanges.value++;
      unawaited(_loadFolder(id));
    }
  }

  Widget? _leavingSettings;
  int _unread = 0, _unreadRevision = 0;
  String _returnLocation = Routes.chat;
  bool _leavingRemovedChat = false;

  @override
  void didUpdateWidget(HomeShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.location != widget.location || oldWidget.session != widget.session) _navigation++;
    if (oldWidget.location != widget.location) _leavingRemovedChat = false;
    if (oldWidget.session != widget.session) {
      _expandedProjects.clear();
      _lastSelection = null;
      oldWidget.session.removeListener(_checkOpenChat);
      _unread = 0;
      _listen();
    }
    if (oldWidget.settings != null && widget.settings == null) _leavingSettings = oldWidget.settings;
    if (!oldWidget.location.startsWith(Routes.settings) && widget.location.startsWith(Routes.settings)) {
      _returnLocation = oldWidget.location;
    }
    _trackOpenChat();
  }

  @override
  void initState() {
    super.initState();
    _listen();
  }

  void _listen() {
    widget.session.addListener(_checkOpenChat);
    _trackOpenChat();
    watchResources(widget.session, {'schedules'}, _refreshUnread);
    _refreshUnread().ignore();
  }

  void _trackOpenChat() {
    final parts = Uri.parse(widget.settings == null ? widget.location : _returnLocation).pathSegments;
    widget.session.openSidebarChat = parts.length == 2 && parts.first == 'c' ? parts.last : null;
  }

  void _checkOpenChat() {
    final settings = widget.settings != null;
    final location = settings ? _returnLocation : widget.location;
    final parts = Uri.parse(location).pathSegments;
    if (parts.length != 2 || parts.first != 'c' || !widget.session.conversationRemoved(parts.last)) return;
    if (settings) {
      _returnLocation = Routes.chat;
    } else if (!_leavingRemovedChat && GoRouter.of(context).state.uri.path == location) {
      _leavingRemovedChat = true;
      _go(Routes.chat);
    }
  }

  // A successful archive may already have closed the mobile drawer via WS.
  // Own Undo here, not in the transient sidebar or the removed row.
  Future<void> _archive(ConversationSummary c) async {
    final session = widget.session;
    if (session.archiveBusy(c.id)) return;
    final config = session.config;
    try {
      await session.archiveConversation(c.id);
      if (!mounted || !identical(session.config, config)) return;
      final title = c.title.replaceAll(RegExp(r'\s+'), ' ').trim();
      final short = title.characters.length > 36 ? '${title.characters.take(36)}…' : title;
      TRSnackbar.show(
        context,
        message: [context.l10n.conversationArchived, if (short.isNotEmpty) short].join(' · '),
        actionLabel: context.l10n.undoArchive,
        onAction: () async {
          if (!mounted || !identical(session.config, config)) return;
          try {
            await session.restoreConversation(c.id);
          } on ApiException catch (e) {
            if (mounted) {
              TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
            }
          }
        },
      );
    } on ApiException catch (e) {
      if (mounted) {
        TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
      }
    }
  }

  Future<void> _refreshUnread() async {
    final session = widget.session;
    final revision = ++_unreadRevision;
    final count = await session.queries.fresh(Queries.unreadSchedules);
    if (mounted && session == widget.session && revision == _unreadRevision && count != _unread) {
      setState(() => _unread = count);
    }
  }

  // The shell lays the main pane out in a different tree below and above its
  // breakpoint. A global key moves the routed content instead of rebuilding
  // it, so a resize keeps the conversation, the draft and the socket.
  final _mainKey = GlobalKey(debugLabel: 'main');

  @override
  void dispose() {
    widget.session.removeListener(_checkOpenChat);
    _unbindMenu();
    _folderChanges.dispose();
    _shell.dispose();
    super.dispose();
  }

  void _go(String location) {
    if (!_shell.mobileOpen) {
      context.go(location);
      return;
    }
    // Pop synchronously so the browser observer can finish consuming the
    // drawer's history entry before GoRouter writes the destination.
    final navigator = Navigator.of(context, rootNavigator: true);
    navigator.pop();
    afterOverlayPop(navigator, () {
      if (mounted) context.go(location);
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings != null;
    final settingsPane = widget.settings ?? _leavingSettings;
    final policy = AppUiPolicy.of(context);
    final mobile = policy.drawer;
    final visible = ModalRoute.isCurrentOf(context) ?? true;
    final chat = TRAppShell(
      swipeMobileDrawer: _swipeBlocks.isEmpty,
      loadingLabel: context.l10n.homeLoadingPage,
      controller: _shell,
      breakpoint: policy.shellBreakpoint,
      sidebarWidth: policy.sidebarWidth,
      onMobileOpenChanged: (open) {
        if (open) FocusManager.instance.primaryFocus?.unfocus();
      },
      layout: TRAppShellLayout.sidebarFirst,
      onSidebarModeChanged: (_) => setState(() {}),
      sidebar: TRAppShellSidebar(
        // Keep the contents at full width even during the collapse animation.
        width: TRMeasurements.sidebarCompactWidth,
        muted: true,
        collapsed: _shell.sidebarMode == TRAppShellSidebarMode.rail,
        scroll: false,
        child: PageStorage(
          bucket: _sidebarStorage,
          child: _SidebarScroll(
            builder: (controller) => ListenableBuilder(
              listenable: Listenable.merge([widget.session, widget.session.activity, _folderChanges]),
              builder: (context, _) => _Sidebar(
                shell: this,
                scrollController: controller,
                onSearch: _searchFromSidebar,
                onArchive: _archive,
                unread: _unread,
                session: widget.session,
                location: widget.location,
                onGo: _go,
              ),
            ),
          ),
        ),
      ),
      main: TRAppShellMain(
        viewportLabel: context.l10n.homeContent,
        child: KeyedSubtree(key: _mainKey, child: widget.child),
      ),
    );
    final distance = ShellLayout.entryTravel(mobile: mobile);
    final travel = Tween<Offset>(
      begin: Offset(distance / MediaQuery.sizeOf(context).width, 0),
      end: Offset.zero,
    );
    return Focus(
      canRequestFocus: false,
      onKeyEvent: _dispatchKey,
      child: TweenAnimationBuilder<double>(
        tween: Tween(end: settings ? 1 : 0),
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TRMotion.normal + TRMotion.fast,
        curve: TRMotion.standard,
        onEnd: () => _leavingSettings = null,
        child: chat,
        builder: (context, progress, child) => Stack(
          fit: StackFit.expand,
          children: [
            Offstage(
              offstage: progress == 1,
              child: IgnorePointer(
                ignoring: settings,
                child: ExcludeFocus(
                  excluding: settings,
                  child: TickerMode(enabled: !settings && progress == 0 && visible, child: child!),
                ),
              ),
            ),
            if (settingsPane != null && (settings || progress > 0))
              IgnorePointer(
                ignoring: !settings,
                child: ExcludeFocus(
                  excluding: !settings,
                  child: Opacity(
                    opacity: progress,
                    child: SlideTransition(
                      position: AlwaysStoppedAnimation(travel.transform(progress)),
                      textDirection: Directionality.of(context),
                      child: TRSurface.page(child: SafeArea(child: settingsPane)),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

bool _mobile(BuildContext context) => AppUiPolicy.of(context).drawer;

// A swipe preview and its replacement route can coexist during layout.
// Share the saved offset via PageStorage, but give each pane one position.
class _SidebarScroll extends StatefulWidget {
  const _SidebarScroll({required this.builder});
  final Widget Function(ScrollController) builder;

  @override
  State<_SidebarScroll> createState() => _SidebarScrollState();
}

class _SidebarScrollState extends State<_SidebarScroll> {
  final _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_controller);
}

// Session updates replace lists. Reuse their indices on the much more frequent
// activity ticks, without retaining stale conversation or project objects.
class _SidebarDirectory {
  List<Project>? _folders;
  List<ConversationSummary>? _chats;
  String? mainId;
  final projectIndices = <String, int>{};
  final byProject = <String?, List<ConversationSummary>>{};
  final chatIndices = <String, int>{};
  final scopes = <String, String?>{};

  void update(AppSession session) {
    final folders = session.projects;
    if (!identical(folders, _folders)) {
      _folders = folders;
      projectIndices.clear();
      for (final p in folders ?? const <Project>[]) {
        projectIndices[p.id] = projectIndices.length;
      }
    }
    final chats = session.conversations;
    if (identical(chats, _chats)) return;
    _chats = chats;
    byProject.clear();
    chatIndices.clear();
    scopes.clear();
    mainId = null;
    for (final c in chats ?? const <ConversationSummary>[]) {
      scopes[c.id] = c.project;
      if (c.isMain) {
        mainId = c.id;
        continue;
      }
      final rows = byProject[c.project] ??= [];
      chatIndices[c.id] = rows.length;
      rows.add(c);
    }
  }
}

class _Sidebar extends StatelessWidget {
  final VoidCallback onSearch;
  final int unread;
  final ValueChanged<ConversationSummary> onArchive;
  final ScrollController scrollController;
  final _HomeShellState shell;
  const _Sidebar({
    required this.shell,
    required this.scrollController,
    required this.onSearch,
    required this.onArchive,
    required this.unread,
    required this.session,
    required this.location,
    required this.onGo,
  });

  final AppSession session;
  final String location;
  final ValueChanged<String> onGo;

  String? get _openConversation {
    final segments = Uri.parse(location).pathSegments;
    return segments.length == 2 && segments.first == 'c' ? segments[1] : null;
  }

  /// The project whose new chat is open (`/p/<id>`).
  String? get _openProject {
    final segments = Uri.parse(location).pathSegments;
    return segments.length == 2 && segments.first == 'p' ? segments[1] : null;
  }

  Future<void> _newProject(BuildContext context) async {
    final p = await showTREditor<Project>(
      context: context,
      builder: (_) => NewProjectDialog(session: session),
    );
    if (p != null) onGo(Routes.project(p.id));
  }

  Future<void> _renameProject(BuildContext context, Project p) => showTREditor<bool>(
    context: context,
    builder: (_) => _RenameProject(session: session, project: p),
  );

  // The drawer and its rows can disappear and reopen during either read or write.
  Future<void> _deleteTarget(
    BuildContext context, {
    required (String, String) key,
    required bool Function() exists,
    required Future<void> Function(bool Function() current) perform,
  }) async {
    final config = session.config;
    final navigation = shell._navigation;
    bool current() =>
        context.mounted &&
        shell.mounted &&
        shell._navigation == navigation &&
        shell.widget.session == session &&
        shell.widget.location == location &&
        identical(config, session.config) &&
        ModalRoute.isCurrentOf(context) != false;
    bool valid() => current() && exists();
    await shell.runCommand(() async {
      try {
        if (valid()) await perform(valid);
      } on ApiException catch (e) {
        if (context.mounted && current()) {
          TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
        }
      }
    }, key: (session, key));
  }

  Future<void> _deleteProject(BuildContext context, Project p) => _deleteTarget(
    context,
    key: ('project', p.id),
    exists: () =>
        session.projects?.any(
          (row) => row.id == p.id && row.name == p.name && row.env == p.env && row.path == p.path,
        ) ==
        true,
    perform: (valid) async {
      final archived = await session.api.archiveCount(project: p.id);
      if (!valid()) return;
      final count = await session.freshProjectCount(p.id);
      if (!context.mounted || !valid()) return;
      final l = context.l10n;
      final confirmed = await confirmDanger(
        context,
        title: l.commonDeletePrompt(p.name),
        action: l.commonDelete,
        description: [
          l.projectDeleteConsequences(count, p.path),
          if (archived > 0) l.deleteProjectArchived(archived),
        ].join('\n\n'),
      );
      if (!confirmed || !valid()) return;
      final navigation = shell._navigation;
      await session.deleteProject(p.id);
      if (_openProject == p.id && context.mounted && shell.mounted && shell._navigation == navigation) {
        onGo(Routes.chat);
      }
    },
  );

  Future<void> _delete(BuildContext context, ConversationSummary c) => _deleteTarget(
    context,
    key: ('conversation', c.id),
    exists: () =>
        session.conversations?.any(
          (row) => row.id == c.id && row.title == c.title && row.project == c.project,
        ) ==
        true,
    perform: (valid) async {
      final l = context.l10n;
      final confirmed = await confirmDanger(
        context,
        title: l.homeDeleteThisConversation,
        action: l.commonDelete,
        description: l.chatDeleteConsequences(c.title),
      );
      if (confirmed && valid()) await session.deleteConversation(c.id);
    },
  );

  @override
  Widget build(BuildContext context) {
    final policy = AppUiPolicy.of(context);
    final projects = session.projects ?? const <Project>[];
    final directory = shell._directory..update(session);
    final projectIndices = directory.projectIndices;
    final open = _openConversation;
    final newProject = _openProject;
    final selected = newProject ?? directory.scopes[open];
    final conversations = session.conversations;
    if (conversations != null) {
      shell._expandedProjects.removeWhere((id) => !projectIndices.containsKey(id));
      shell._selectFolder(location, projectIndices.containsKey(selected) ? selected : null);
    }
    // Opening a cached folder can restore its pages synchronously.
    directory.update(session);
    final mainId = directory.mainId;
    final byProject = directory.byProject;
    final hidden = <String?, List<ConversationActivity>>{};
    for (final a in session.activity.all) {
      if (!directory.scopes.containsKey(a.id)) {
        (hidden[projectIndices.containsKey(a.project) ? a.project : null] ??= []).add(a);
      }
    }
    final unmatched = _Signal.highest(hidden[null] ?? const []);
    final global = byProject[null] ?? const <ConversationSummary>[];

    Widget folder(int index) {
      final p = projects[index];
      return _ProjectGroup(
        key: PageStorageKey(p.id),
        project: p,
        session: session,
        environment: session.environmentName(p.env),
        conversations: byProject[p.id] ?? const [],
        hiddenActivity: hidden[p.id] ?? const [],
        expanded: shell._expandedProjects.contains(p.id),
        active: selected == p.id,
        onToggle: () => shell._toggleFolder(p.id),
        newChatOpen: newProject == p.id,
        onGo: onGo,
        onRename: () => _renameProject(context, p),
        onDeleteProject: () => _deleteProject(context, p),
      );
    }

    Widget chats(String? id, List<ConversationSummary> rows) {
      return _NavigationRun(
        key: ValueKey(('chats', id)),
        nested: id != null,
        count: rows.length + (session.hasMoreConversations(id) ? 1 : 0),
        indexOf: (key) => directory.scopes[key] == id ? directory.chatIndices[key] : null,
        idAt: (i) => i == rows.length ? 'more' : rows[i].id,
        buildRow: (i) {
          if (i == rows.length) return _loadMore(context, session, id);
          final c = rows[i];
          return _ConversationRow(
            key: ValueKey(c.id),
            conversation: c,
            activity: session.activity[c.id],
            selected: c.id == open,
            onOpen: () => onGo(Routes.conversation(c.id)),
            onArchive: session.archiveBusy(c.id) ? null : () => onArchive(c),
            onDelete: () => _delete(context, c),
          );
        },
      );
    }

    // Split only at expanded scopes. Collapsed projects share one lazy run,
    // rather than mounting a sliver (and its first row) for every folder.
    Iterable<Widget> projectRuns() sync* {
      final ends = [for (final id in shell._expandedProjects) projectIndices[id]!]..sort();
      var start = 0;
      for (final end in [...ends, projects.length - 1]) {
        if (end < start) continue;
        final base = start;
        yield _NavigationRun(
          key: ValueKey(('folders', base == 0 ? null : projects[base - 1].id)),
          folders: true,
          firstGap: base != 0,
          count: end - base + 1,
          indexOf: (id) => (projectIndices[id] ?? -1) - base,
          idAt: (i) => projects[base + i].id,
          buildRow: (i) => folder(base + i),
        );
        final id = projects[end].id;
        if (shell._expandedProjects.contains(id)) yield chats(id, byProject[id] ?? const []);
        start = end + 1;
      }
    }

    final inSettings = location == Routes.settings || location.startsWith('${Routes.settings}/');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: _SidebarPane(
            body: Builder(
              builder: (context) => CollectionContinuation(
                controller: scrollController,
                child: CustomScrollView(
                  key: const PageStorageKey('sidebar'),
                  controller: scrollController,
                  slivers: [
                    SliverPadding(
                      padding: ShellLayout.sidebarBody(context, hasFooter: true),
                      sliver: SliverMainAxisGroup(
                        slivers: [
                          SliverToBoxAdapter(
                            child: _LibraryNavigation(
                              mainId: mainId,
                              mainSelected: mainId != null && mainId == open,
                              activity: mainId == null ? null : session.activity[mainId],
                              unmatched: unmatched,
                              location: location,
                              unread: unread,
                              onGo: onGo,
                              onSearch: onSearch,
                            ),
                          ),
                          if (conversations == null)
                            SliverToBoxAdapter(
                              child: session.conversationError == null
                                  ? const _LoadingConversations()
                                  : Column(
                                      children: [
                                        ErrorAlert(session.conversationError!),
                                        TRButton(
                                          onPressed: session.refreshConversations,
                                          child: Text(context.l10n.routerRetry),
                                        ),
                                      ],
                                    ),
                            )
                          else ...[
                            SliverToBoxAdapter(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  TRNavigationSection.heading(
                                    label: Text(context.l10n.homeProjects),
                                    action: !policy.drawer && projects.isEmpty
                                        ? null
                                        : TRIconButton(
                                            icon: const Icon(LucideIcons.folderPlus),
                                            label: context.l10n.homeNewProject,
                                            appearance: AppAction.auxiliary,
                                            uiSize: UnumSize.navigation(context),
                                            onPressed: () => _newProject(context),
                                          ),
                                  ),
                                  TRNavigationGroup(
                                    children: [
                                      if (!policy.drawer && projects.isEmpty)
                                        TRNavigationRow(
                                          compact: true,
                                          uiSize: UnumSize.navigation(context),
                                          leading: const Icon(LucideIcons.folderPlus),
                                          label: Text(context.l10n.homeNewProject),
                                          disclosure: false,
                                          onPressed: () => _newProject(context),
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            ...projectRuns(),
                            if (session.hasMoreProjects)
                              SliverToBoxAdapter(
                                child: TRNavigationGroup(
                                  children: [
                                    TRNavigationRow(
                                      compact: true,
                                      uiSize: UnumSize.navigation(context),
                                      leading: const Icon(LucideIcons.listPlus),
                                      label: Text(context.l10n.commonLoadMore),
                                      disclosure: false,
                                      enabled: !session.loadingProjects,
                                      onPressed: () async {
                                        try {
                                          await session.loadMoreProjects();
                                        } on ApiException catch (e) {
                                          if (context.mounted) {
                                            TRToast.show(
                                              context,
                                              message: e.message,
                                              variant: TRStatusVariant.danger,
                                            );
                                          }
                                        }
                                      },
                                    ),
                                  ],
                                ),
                              ),
                            SliverToBoxAdapter(
                              child: TRNavigationSection.heading(label: Text(context.l10n.homeConversations)),
                            ),
                            if (global.isEmpty && !session.hasMoreConversations(null))
                              SliverToBoxAdapter(
                                child: Padding(
                                  padding: EdgeInsets.symmetric(horizontal: AppGap.of(context).group),
                                  child: AppText.support(context.l10n.homeNoConversationsYet),
                                ),
                              )
                            else
                              chats(null, global),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        Padding(
          padding: ShellLayout.sidebarFooter,
          child: TRNavigationGroup(
            children: [
              if (policy.drawer)
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    TRIconButton(
                      icon: const Icon(LucideIcons.settings),
                      label: context.l10n.settingsTitle,
                      uiSize: UnumSize.navigation(context),
                      onPressed: () => onGo(Routes.settings),
                    ),
                    TRAppShellClose(icon: Icon(LucideIcons.x), label: context.l10n.homeCloseNavigation),
                  ],
                )
              else
                TRNavigationRow(
                  leading: const Icon(LucideIcons.settings),
                  label: Text(context.l10n.settingsTitle),
                  disclosure: false,
                  selected: inSettings,
                  trailing: policy.touch ? null : AppText.hintLabel(_settingsKey.label),
                  onPressed: () => onGo(Routes.settings),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _LibraryNavigation extends StatelessWidget {
  const _LibraryNavigation({
    this.mainId,
    this.mainSelected = false,
    this.activity,
    this.unmatched,
    this.location,
    this.unread = 0,
    this.onGo,
    this.onSearch,
  });
  final String? mainId;
  final bool mainSelected;
  final ConversationActivity? activity;
  final _Signal? unmatched;
  final VoidCallback? onSearch;
  final String? location;
  final int unread;
  final ValueChanged<String>? onGo;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return TRNavigationGroup(
      children: [
        if (mainId != null || onGo == null)
          TRNavigationRow(
            leading: const Icon(LucideIcons.sparkles),
            label: _ActivityTitle('Unum', _Signal.of(activity), phase: activity?.phase),
            disclosure: false,
            selected: mainSelected,
            onPressed: mainId == null ? null : () => onGo!(Routes.conversation(mainId!)),
            trailing: unmatched == null ? null : _ActivityMarker(unmatched!),
          ),
        TRNavigationRow(
          leading: const Icon(LucideIcons.search),
          label: Text(l.commonSearch),
          disclosure: false,
          onPressed: onSearch,
          trailing: mainId == null && unmatched != null
              ? _ActivityMarker(unmatched!)
              : AppUiPolicy.of(context).touch
              ? null
              : AppText.hintLabel(_paletteKey.label),
        ),
        for (final (path, icon, label) in [
          (Routes.notes, LucideIcons.notebook, l.notesTitle),
          (Routes.capsules, LucideIcons.blocks, l.settingsCapsules),
          (Routes.schedules, LucideIcons.calendarClock, l.schedulesTitle),
          (Routes.files, LucideIcons.folder, l.settingsFiles),
        ])
          TRNavigationRow(
            leading: Icon(icon),
            label: Text(label),
            disclosure: false,
            selected: location == path || location?.startsWith('$path/') == true,
            onPressed: onGo == null ? null : () => onGo!(path),
            trailing: path == Routes.schedules && unread > 0
                ? TRBadge(
                    variant: TRStatusVariant.info,
                    child: Text('$unread', semanticsLabel: l.scheduleUpdates('$unread')),
                  )
                : null,
          ),
        TRNavigationRow(
          leading: const Icon(LucideIcons.squarePen),
          label: Text(l.chatNewConversation),
          disclosure: false,
          selected: location == Routes.chat,
          onPressed: onGo == null ? null : () => onGo!(Routes.chat),
        ),
      ],
    );
  }
}

class _SidebarPane extends StatelessWidget {
  const _SidebarPane({required this.body});
  final Widget body;

  @override
  Widget build(BuildContext context) {
    // Only integrated window controls need a header. An empty floating
    // header would apply a zero-height gradient mask to the entire list.
    if (!WindowPane.integrated(context)) return body;
    return WindowPane(
      header: TRPaneHeader.standard(
        leadingAlignment: TRPaneHeaderLeadingAlignment.box,
        leading: TRPaneLeading.custom(
          WindowPane.leading(HomeShell._toggle(context), paneWidth: TRMeasurements.sidebarCompactWidth),
        ),
        title: const TRPaneTitle.text(''),
      ),
      body: body,
    );
  }
}

class SidebarLoading extends StatelessWidget {
  const SidebarLoading({super.key});

  @override
  Widget build(BuildContext context) {
    return _SidebarPane(
      body: Builder(
        builder: (context) => ListView(
          primary: false,
          padding: ShellLayout.sidebarBody(context, hasFooter: false),
          children: const [_LibraryNavigation(), _LoadingConversations()],
        ),
      ),
    );
  }
}

class _LoadingConversations extends StatelessWidget {
  const _LoadingConversations();
  @override
  Widget build(BuildContext context) {
    final policy = AppUiPolicy.of(context);
    final size = UnumSize.navigation(context);
    final slot = TRSkeleton.iconAction(uiSize: size, animate: false);
    Widget row(double width) => TRNavigationRow(
      compact: true,
      uiSize: size,
      disclosure: false,
      label: LoadingLine(width),
      revealActions: !policy.touch,
      trailing: policy.useSheet ? null : slot,
    );
    // Match _NavigationRun: each sliver row owns a single navigation group,
    // with density-aware spacing between rows, including the first child.
    Widget run(List<Widget> rows) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppGap.of(context).caption,
      children: [
        for (final row in rows) TRNavigationGroup(children: [row]),
      ],
    );
    return LoadingRegion(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TRNavigationSection.heading(
            label: Text(context.l10n.homeProjects),
            action: TRSkeleton.iconAction(uiSize: size, animate: false),
          ),
          run([
            TRNavigationRow(
              compact: true,
              uiSize: UnumSize.project(context),
              leading: const Icon(LucideIcons.folder),
              label: const LoadingLine(.58),
              description: const LoadingLine(.32),
              revealActions: !policy.touch,
              trailing: policy.useSheet
                  ? null
                  : Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: AppGap.of(context).toolbar,
                      children: [slot, slot],
                    ),
            ),
            for (final width in const [.75, .46])
              Padding(padding: ShellLayout.projectChildren, child: row(width)),
          ]),
          TRNavigationSection.heading(label: Text(context.l10n.homeConversations)),
          run([
            for (final w in const [.78, .63, .84, .53, .72]) row(w),
          ]),
        ],
      ),
    );
  }
}

/// Equal-height runs use the actual design-system row as a measuring sample.
/// Unlike a mixed SliverList, this has an exact range before the first drag,
/// including text scaling, nested rows and the last page of global chats.
class _NavigationRun extends StatelessWidget {
  const _NavigationRun({
    super.key,
    required this.count,
    required this.indexOf,
    required this.idAt,
    required this.buildRow,
    this.nested = false,
    this.folders = false,
    this.firstGap = false,
  });

  final bool nested, folders, firstGap;
  final int count;
  final int? Function(String) indexOf;
  final String Function(int) idAt;
  final Widget Function(int) buildRow;

  @override
  Widget build(BuildContext context) {
    if (count == 0) return const SliverToBoxAdapter(child: SizedBox.shrink());
    // The very first project and global chat directly follow their heading.
    final policy = AppUiPolicy.of(context);
    final skip = nested || firstGap ? 0 : 1;
    Widget slot(Widget child, {Key? key, bool gap = true}) {
      Widget row = TRNavigationGroup(children: [child]);
      if (nested) {
        row = TRDisclosureRegion(
          open: true,
          child: Padding(padding: ShellLayout.projectChildren, child: row),
        );
      }
      return Padding(
        key: key,
        padding: gap ? EdgeInsets.only(top: AppGap.of(context).caption) : EdgeInsets.zero,
        child: row,
      );
    }

    int? locate(String id) {
      final i = indexOf(id);
      return i == null || i < skip || i >= count ? null : i - skip;
    }

    return SliverMainAxisGroup(
      slivers: [
        if (skip == 1) SliverToBoxAdapter(child: slot(buildRow(0), gap: false)),
        if (count > skip)
          SidebarAnchor(
            count: count - skip,
            idAt: (i) => idAt(i + skip),
            indexOf: locate,
            sliver: SliverPrototypeExtentList.builder(
              prototypeItem: slot(
                TRNavigationRow(
                  compact: true,
                  uiSize: folders ? UnumSize.project(context) : UnumSize.navigation(context),
                  label: const Text(' '),
                  description: folders ? const Text(' ') : null,
                  leading: folders ? const Icon(LucideIcons.folder) : null,
                  trailing: policy.useSheet
                      ? null
                      : TRSkeleton.iconAction(uiSize: UnumSize.navigation(context), animate: false),
                ),
              ),
              itemCount: count - skip,
              findChildIndexCallback: (key) => locate((key as ValueKey<String>).value),
              itemBuilder: (_, i) => slot(buildRow(i + skip), key: ValueKey(idAt(i + skip))),
            ),
          ),
      ],
    );
  }
}

/// Tap to fold saved chats; the contextual shortcut preselects this project.
class _ProjectGroup extends StatefulWidget {
  const _ProjectGroup({
    super.key,
    required this.project,
    required this.session,
    required this.environment,
    required this.conversations,
    required this.hiddenActivity,
    required this.expanded,
    required this.active,
    required this.onToggle,
    required this.newChatOpen,
    required this.onGo,
    required this.onRename,
    required this.onDeleteProject,
  });

  final Project project;
  final AppSession session;
  final String environment;
  final List<ConversationSummary> conversations;
  final List<ConversationActivity> hiddenActivity;
  final bool expanded, active;
  final VoidCallback onToggle;
  final bool newChatOpen;
  final ValueChanged<String> onGo;
  final VoidCallback onRename;
  final VoidCallback onDeleteProject;

  @override
  State<_ProjectGroup> createState() => _ProjectGroupState();
}

class _ProjectGroupState extends State<_ProjectGroup> {
  bool _menuOpen = false;

  void _setMenuOpen(bool open) {
    if (mounted && _menuOpen != open) setState(() => _menuOpen = open);
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.project;
    final policy = AppUiPolicy.of(context);
    final l = context.l10n;
    void newChat() => widget.onGo(Routes.project(p.id));
    final signal = _Signal.highest([
      ...widget.hiddenActivity,
      if (!widget.expanded)
        for (final c in widget.conversations) widget.session.activity[c.id],
    ]);
    final actions = [
      TRMenuItem(
        leadingIcon: const Icon(LucideIcons.pencil),
        onPressed: widget.onRename,
        child: Text(l.homeRename),
      ),
      TRMenuItem(
        leadingIcon: const Icon(LucideIcons.trash2),
        onPressed: widget.onDeleteProject,
        child: Text(l.homeDeleteProject),
      ),
    ];
    return _ItemActions(
      label: l.projectOptions(p.name),
      onMenuChanged: _setMenuOpen,
      actions: [
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.plus),
          onPressed: newChat,
          child: Text(l.chatNewConversation),
        ),
        ...actions,
      ],
      child: Semantics(
        container: true,
        expanded: widget.expanded,
        child: TRNavigationRow(
          compact: true,
          revealActions: !policy.touch,
          uiSize: UnumSize.project(context),
          leading: Icon(widget.expanded ? LucideIcons.folderOpen : LucideIcons.folder),
          keepActionsVisible: _menuOpen,
          // The folder has two actions. Use only the end (menu) slot for activity.
          actionPlaceholder: policy.touch
              ? null
              : signal == null
              ? const SizedBox.shrink()
              : Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: SizedBox.square(
                    dimension: TRControlMetrics.heightOf(UnumSize.navigation(context)),
                    child: Center(child: _ActivityMarker(signal)),
                  ),
                ),
          label: _ActivityTitle(p.name, policy.touch ? signal : null),
          description: Text(widget.environment, maxLines: 1, overflow: TextOverflow.ellipsis),
          disclosure: false,
          onPressed: widget.onToggle,
          selected: widget.active && (widget.newChatOpen || !widget.expanded),
          trailing: policy.useSheet
              ? null
              : Row(
                  spacing: AppGap.of(context).toolbar,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TRIconButton(
                      label: l.projectNewChat(p.name),
                      appearance: AppAction.auxiliary,
                      uiSize: UnumSize.navigation(context),
                      icon: const Icon(LucideIcons.plus),
                      onPressed: newChat,
                    ),
                    TRMenu.icon(
                      icon: const Icon(LucideIcons.ellipsis),
                      label: l.projectOptions(p.name),
                      uiSize: UnumSize.navigation(context),
                      menuChildren: actions,
                      onOpen: () => _setMenuOpen(true),
                      onClose: () => _setMenuOpen(false),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

Widget _loadMore(BuildContext context, AppSession session, String? project) => TRNavigationRow(
  compact: true,
  uiSize: UnumSize.navigation(context),
  leading: const Icon(LucideIcons.listPlus),
  label: Text(context.l10n.commonLoadMore),
  disclosure: false,
  enabled: !session.loadingMoreConversations(project),
  onPressed: () async {
    try {
      await session.loadMoreConversations(project);
    } on ApiException catch (e) {
      if (context.mounted) {
        TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
      }
    }
  },
);

class _ItemActions extends StatelessWidget {
  const _ItemActions({required this.label, required this.actions, required this.child, this.onMenuChanged});
  final ValueChanged<bool>? onMenuChanged;
  final String label;
  final List<TRMenuItem> actions;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // Use the same secondary-click target even in a narrow desktop window.
    // TRContextMenu anchors touch long presses at the pointer by default.
    // Only phones override that gesture with a labelled sheet.
    return TRContextMenu(
      skipTraversal: true,
      menuChildren: actions,
      onOpen: () => onMenuChanged?.call(true),
      onClose: () => onMenuChanged?.call(false),
      child: AppUiPolicy.of(context).useSheet
          ? GestureDetector(
              onLongPress: () {
                HapticFeedback.selectionClick();
                TRAdaptiveActions.show(context, actions, label: label);
              },
              child: child,
            )
          : child,
    );
  }
}

class _ConversationRow extends StatefulWidget {
  const _ConversationRow({
    super.key,
    required this.conversation,
    required this.activity,
    required this.selected,
    required this.onOpen,
    required this.onArchive,
    required this.onDelete,
  });

  final ConversationSummary conversation;
  final ConversationActivity? activity;
  final bool selected;
  final VoidCallback onOpen;
  final VoidCallback? onArchive;
  final VoidCallback onDelete;

  @override
  State<_ConversationRow> createState() => _ConversationRowState();
}

class _ConversationRowState extends State<_ConversationRow> {
  bool _menuOpen = false;
  // The sidebar receives progress for every conversation. Reuse this row's
  // subtree until its presentation changes. Actions read the latest widget.
  (String, _Signal?, TurnPhase?, bool, bool, bool, bool, bool, TRUiSize, AppLocalizations)? _presentation;
  Widget? _row;

  void _setMenuOpen(bool open) {
    if (mounted && _menuOpen != open) setState(() => _menuOpen = open);
  }

  @override
  Widget build(BuildContext context) {
    final conversation = widget.conversation;
    final activity = widget.activity;
    final signal = _Signal.of(activity);
    final policy = AppUiPolicy.of(context);
    final l = context.l10n;
    final presentation = (
      conversation.title,
      signal,
      activity?.phase,
      widget.selected,
      widget.onArchive != null,
      _menuOpen,
      policy.touch,
      policy.useSheet,
      UnumSize.navigation(context),
      l,
    );
    if (_presentation == presentation) return _row!;
    _presentation = presentation;
    final label = l.commonOptions(conversation.title);
    final actions = [
      TRMenuItem(
        leadingIcon: const Icon(LucideIcons.archive),
        onPressed: widget.onArchive == null ? null : () => widget.onArchive?.call(),
        child: Text(l.archiveConversation),
      ),
      TRMenuItem(
        leadingIcon: const Icon(LucideIcons.trash2),
        onPressed: () => widget.onDelete(),
        child: Text(l.commonDelete),
      ),
    ];
    return _row = _ItemActions(
      label: label,
      actions: actions,
      onMenuChanged: _setMenuOpen,
      child: TRNavigationRow(
        compact: true,
        revealActions: !policy.touch,
        uiSize: UnumSize.navigation(context),
        keepActionsVisible: _menuOpen,
        // Keep the menu mounted when activity starts or finishes.
        actionPlaceholder: policy.touch
            ? null
            : signal == null
            ? const SizedBox.shrink()
            : _ActivityMarker(signal, phase: activity?.phase),
        label: _ActivityTitle(conversation.title, policy.touch ? signal : null, phase: activity?.phase),
        selected: widget.selected,
        disclosure: false,
        onPressed: () => widget.onOpen(),
        trailing: policy.useSheet
            ? null
            : TRMenu.icon(
                icon: const Icon(LucideIcons.ellipsis),
                label: label,
                uiSize: UnumSize.navigation(context),
                menuChildren: actions,
                onOpen: () => _setMenuOpen(true),
                onClose: () => _setMenuOpen(false),
              ),
      ),
    );
  }
}

// One marker per destination. A folded folder and the phone menu show the
// highest priority among their hidden conversations, never a second count.
enum _Signal {
  unread,
  error,
  running,
  waiting;

  static _Signal? of(ConversationActivity? item) => switch (item?.state) {
    'waiting' => waiting,
    'running' => running,
    _ when item == null || !item.unread => null,
    _ when item.outcome == 'failed' || item.outcome == 'interrupted' => error,
    _ => unread,
  };

  static _Signal? highest(Iterable<ConversationActivity?> items) {
    _Signal? best;
    for (final item in items) {
      final signal = of(item);
      if (signal != null && (best == null || signal.index > best.index)) best = signal;
      if (best == waiting) break;
    }
    return best;
  }

  String label(AppLocalizations l) => switch (this) {
    waiting => l.homeActivityWaiting,
    running => l.homeActivityRunning,
    error => l.homeActivityError,
    unread => l.homeActivityUnread,
  };

  Widget marker(BuildContext context) {
    final colors = context.tinyrackTheme;
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: ShellLayout.activitySlot,
        child: Center(
          child: switch (this) {
            waiting => Transform.rotate(
              angle: pi / 4,
              child: ColoredBox(
                color: colors.warningForeground,
                child: const SizedBox.square(dimension: ShellLayout.activityDot),
              ),
            ),
            running => const TRSpinner(uiSize: TRVisualSize.sm, variant: TRSpinnerVariant.primary),
            error => Icon(
              LucideIcons.circleAlert,
              color: colors.dangerForeground,
              size: ShellLayout.activitySlot,
            ),
            unread => DecoratedBox(
              decoration: BoxDecoration(shape: BoxShape.circle, color: colors.infoForeground),
              child: const SizedBox.square(dimension: ShellLayout.activityDot),
            ),
          },
        ),
      ),
    );
  }
}

class _ActivityTitle extends StatelessWidget {
  const _ActivityTitle(this.title, this.signal, {this.phase});
  final TurnPhase? phase;
  final String title;
  final _Signal? signal;
  @override
  Widget build(BuildContext context) {
    final text = Text(title, maxLines: 1, overflow: TextOverflow.ellipsis);
    final status = signal;
    if (status == null) return text;
    return Row(
      spacing: AppGap.of(context).caption,
      children: [
        Expanded(child: text),
        _ActivityMarker(status, phase: phase),
      ],
    );
  }
}

class _ActivityMarker extends StatelessWidget {
  const _ActivityMarker(this.status, {this.phase});
  final _Signal status;
  final TurnPhase? phase;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final label = switch (phase) {
      TurnPhase.preparing => l.activityReviewingYourRequest,
      TurnPhase.executing => l.activityWorkingOnYourRequest,
      TurnPhase.generating => l.activityPreparingTheNextAction,
      TurnPhase.reviewing => l.activityReviewingTheResults,
      TurnPhase.reasoning => l.chatThinking,
      TurnPhase.responding => l.activityWritingAReply,
      TurnPhase.compacting => l.activityCompacting('').trim(),
      null => status.label(l),
    };
    return Semantics(
      label: label,
      child: TRTooltip(message: label, child: status.marker(context)),
    );
  }
}

/// The name stays in the open editor until the server accepts it.
class _RenameProject extends StatefulWidget {
  const _RenameProject({required this.session, required this.project});
  final AppSession session;
  final Project project;
  @override
  State<_RenameProject> createState() => _RenameProjectState();
}

class _RenameProjectState extends State<_RenameProject> with CommandLane, EditorSubmission {
  late final _name = TextEditingController(text: widget.project.name);
  bool get _valid => _name.text.trim().isNotEmpty && _name.text.trim() != widget.project.name;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Future<void> writeSubmission() => widget.session.renameProject(widget.project.id, _name.text.trim());

  @override
  Widget build(BuildContext context) => AppEditor(
    title: Text(context.l10n.homeRenameProject),
    busy: submitting,
    fields: {_name: widget.project.name},
    content: TRTextField(
      label: context.l10n.commonName,
      controller: _name,
      autofocus: true,
      errorText: submissionError,
      onChanged: (_) => clearSubmissionError(),
      onSubmitted: (_) {
        if (_valid) submit();
      },
    ),
    primaryAction: ListenableBuilder(
      listenable: _name,
      builder: (context, _) => TRButton(
        intent: AppAction.commit,
        loading: submitting,
        onPressed: submitting || !_valid ? null : submit,
        child: Text(context.l10n.homeRename),
      ),
    ),
  );
}
