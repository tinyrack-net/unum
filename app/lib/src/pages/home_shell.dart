import '../command_lane.dart';
import '../action_roles.dart';
import '../shell_layout.dart';
import '../control_sizes.dart';
import '../live_resources.dart';
import '../queries.dart';
import '../device/window_frame.dart';
import '../device/window_menu.dart';

import 'dart:async';

import 'dart:math' show pi;

import 'package:flutter/services.dart'
    show HapticFeedback, HardwareKeyboard, KeyEvent, KeyDownEvent, LogicalKeyboardKey;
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

part 'command_center.dart';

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
  // The drawer route is disposed between visits. Keep list and fold state here.
  final _sidebarStorage = PageStorageBucket();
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
    const breakpoint = TRAppShellBreakpoint.sm;
    final mobile = breakpoint.isMobile(MediaQuery.sizeOf(context).width);
    final visible = ModalRoute.isCurrentOf(context) ?? true;
    final chat = TRAppShell(
      swipeMobileDrawer: true,
      loadingLabel: context.l10n.homeLoadingPage,
      controller: _shell,
      // Tablets (768-1023 px) keep the sidebar; phones get the drawer.
      breakpoint: breakpoint,
      sidebarWidth: mobile ? double.infinity : TRMeasurements.sidebarCompactWidth,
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
              listenable: Listenable.merge([widget.session, widget.session.activity]),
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

bool _mobile(BuildContext context) => TRAppShellBreakpoint.sm.isMobile(MediaQuery.sizeOf(context).width);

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

  Future<void> _renameProject(BuildContext context, Project p) async {
    final name = TextEditingController(text: p.name);
    final ok = await showTREditor<bool>(
      context: context,
      builder: (context) => AppEditor(
        title: Text(context.l10n.homeRenameProject),
        content: TRTextField(label: context.l10n.commonName, controller: name, autofocus: true),

        fields: {name: p.name},
        primaryAction: ValueListenableBuilder(
          valueListenable: name,
          builder: (context, value, _) => TRButton(
            intent: AppAction.commit,
            onPressed: value.text.trim().isEmpty || value.text.trim() == p.name
                ? null
                : () => Navigator.pop(context, true),
            child: Text(context.l10n.homeRename),
          ),
        ),
      ),
    );
    if (ok == true && name.text.trim().isNotEmpty) {
      try {
        await session.renameProject(p.id, name.text.trim());
      } on ApiException catch (e) {
        if (context.mounted) {
          TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
        }
      }
    }
    name.dispose();
  }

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
      final archive = await session.api.archiveList();
      if (!valid()) return;
      final count = await session.freshProjectCount(p.id);
      if (!context.mounted || !valid()) return;
      final archived = archive.conversations.where((row) => row.conversation.project == p.id).length;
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
    final mobile = _mobile(context);
    final conversations = session.conversations;
    final byProject = <String?, List<ConversationSummary>>{};
    final known = <String>{};
    for (final c in conversations ?? const <ConversationSummary>[]) {
      (byProject[c.project] ??= []).add(c);
      known.add(c.id);
    }
    final projects = session.projects ?? const <Project>[];
    // Folded and paginated folders can have activity before any rows are loaded.
    final hidden = <String?, List<ConversationActivity>>{null: [], for (final p in projects) p.id: []};
    for (final a in session.activity.all) {
      if (!known.contains(a.id)) (hidden[a.project] ?? hidden[null]!).add(a);
    }
    final unmatched = _Signal.highest(hidden[null]!);
    final open = _openConversation;
    void newChat() => onGo(Routes.chat);
    final inSettings = location == Routes.settings || location.startsWith('${Routes.settings}/');
    // One inset for every block, so the brand, the rows, the section label
    // and the footer share a left edge. The brand bar stands at the pane
    // header height, so its rule and the header rules beside it line up.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: WindowPane(
            scrollController: scrollController,
            header: TRPaneHeader.standard(
              leadingAlignment: TRPaneHeaderLeadingAlignment.box,
              leading: WindowPane.integrated(context)
                  ? TRPaneLeading.custom(
                      WindowPane.leading(
                        HomeShell._toggle(context),
                        paneWidth: TRMeasurements.sidebarCompactWidth,
                      ),
                    )
                  : null,
              title: TRPaneTitle.custom(
                Row(
                  spacing: TRLayoutGap.group,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!WindowPane.integrated(context)) const _Logo(),
                    // Unknown activity may also belong to a global chat. Don't
                    // attribute overflow to a particular folder or section.
                    if (unmatched != null)
                      Semantics(
                        label: unmatched.label(context.l10n),
                        child: TRTooltip(
                          message: unmatched.label(context.l10n),
                          child: unmatched.marker(context),
                        ),
                      ),
                    if (!WindowPane.integrated(context))
                      Flexible(child: AppText.paneTitle(session.status?.name ?? 'Unum', truncate: true)),
                  ],
                ),
              ),
              trailing: mobile
                  ? TRPaneTrailing.icons(
                      TRAppShellClose(icon: Icon(LucideIcons.x), label: context.l10n.homeCloseNavigation),
                    )
                  : null,
              paneActions: [
                if (!mobile)
                  TRPaneAction(
                    iconOnly: true,
                    icon: LucideIcons.squarePen,
                    label: context.l10n.chatNewConversation,
                    onPressed: newChat,
                  ),
              ],
            ),
            body: Builder(
              // Each navigation group already lays out all its rows. Measure the
              // few sections together instead of extrapolating the conversation
              // group's height from the visible projects and section labels.
              builder: (context) => SingleChildScrollView(
                key: const PageStorageKey('sidebar'),
                controller: scrollController,
                padding: ShellLayout.sidebarBody(context, hasFooter: true),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _LibraryNavigation(location: location, unread: unread, onGo: onGo, onSearch: onSearch),
                    if (conversations == null) ...[
                      if (session.conversationError == null)
                        const _LoadingConversations()
                      else ...[
                        ErrorAlert(session.conversationError!),
                        TRButton(
                          onPressed: session.refreshConversations,
                          child: Text(context.l10n.routerRetry),
                        ),
                      ],
                    ] else ...[
                      TRNavigationSection.heading(
                        label: Text(context.l10n.homeProjects),
                        action: !mobile && projects.isEmpty
                            ? null
                            : TRIconButton(
                                icon: const Icon(LucideIcons.folderPlus),
                                label: context.l10n.homeNewProject,
                                appearance: AppAction.auxiliary,
                                uiSize: UnumSize.navigation(mobile: mobile),
                                onPressed: () => _newProject(context),
                              ),
                      ),
                      TRNavigationGroup(
                        children: [
                          if (!mobile && projects.isEmpty)
                            TRNavigationRow(
                              compact: true,
                              uiSize: UnumSize.desktopChrome,
                              leading: const Icon(LucideIcons.folderPlus),
                              label: Text(context.l10n.homeNewProject),
                              disclosure: false,
                              onPressed: () => _newProject(context),
                            ),
                          for (final p in projects)
                            _ProjectGroup(
                              key: PageStorageKey(p.id),
                              project: p,
                              session: session,
                              environment: session.environmentName(p.env),
                              conversations: byProject[p.id] ?? const [],
                              hiddenActivity: hidden[p.id]!,
                              openConversation: open,
                              newChatOpen: _openProject == p.id,
                              onGo: onGo,
                              archiveBusy: session.archiveBusy,
                              onArchive: onArchive,
                              onDelete: (c) => _delete(context, c),
                              onRename: () => _renameProject(context, p),
                              onDeleteProject: () => _deleteProject(context, p),
                            ),
                        ],
                      ),
                      TRNavigationSection.heading(label: Text(context.l10n.homeConversations)),
                      if (!conversations.any((c) => c.project == null) && !session.hasMoreConversations(null))
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: TRLayoutGap.group),
                          child: AppText.support(context.l10n.homeNoConversationsYet),
                        )
                      else
                        TRNavigationGroup(
                          children: [
                            for (final c in conversations.where((c) => c.project == null))
                              _ConversationRow(
                                key: ValueKey(c.id),
                                conversation: c,
                                activity: session.activity[c.id],
                                selected: c.id == open,
                                onOpen: () => onGo(Routes.conversation(c.id)),
                                onArchive: session.archiveBusy(c.id) ? null : () => onArchive(c),
                                onDelete: () => _delete(context, c),
                              ),
                            if (session.hasMoreConversations(null)) _loadMore(context, session, null),
                          ],
                        ),
                    ],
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
              if (mobile)
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    TRIconButton(
                      icon: const Icon(LucideIcons.settings),
                      label: context.l10n.settingsTitle,
                      uiSize: UnumSize.touch,
                      onPressed: () => onGo(Routes.settings),
                    ),
                    TRIconButton(
                      intent: AppAction.commit,
                      appearance: AppAction.submit,
                      uiSize: UnumSize.touch,
                      icon: const Icon(LucideIcons.squarePen),
                      onPressed: newChat,
                      label: context.l10n.chatNewConversation,
                    ),
                  ],
                )
              else
                TRNavigationRow(
                  leading: const Icon(LucideIcons.settings),
                  label: Text(context.l10n.settingsTitle),
                  disclosure: false,
                  selected: inSettings,
                  trailing: AppText.hintLabel(_settingsKey.label),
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
  const _LibraryNavigation({this.location, this.unread = 0, this.onGo, this.onSearch});
  final VoidCallback? onSearch;
  final String? location;
  final int unread;
  final ValueChanged<String>? onGo;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return TRNavigationGroup(
      children: [
        TRNavigationRow(
          leading: const Icon(LucideIcons.search),
          label: Text(l.commonSearch),
          disclosure: false,
          onPressed: onSearch,
          trailing: _mobile(context) ? null : AppText.hintLabel(_paletteKey.label),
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
      ],
    );
  }
}

class SidebarLoading extends StatelessWidget {
  const SidebarLoading({super.key});

  @override
  Widget build(BuildContext context) {
    return ListView(
      primary: false,
      padding: ShellLayout.sidebarBody(context, hasFooter: false),
      children: const [_LibraryNavigation(), _LoadingConversations()],
    );
  }
}

class _LoadingConversations extends StatelessWidget {
  const _LoadingConversations();
  @override
  Widget build(BuildContext context) {
    final mobile = _mobile(context);
    final size = UnumSize.navigation(mobile: mobile);
    const slot = TRSkeleton.iconAction(uiSize: UnumSize.desktopChrome, animate: false);
    Widget row(double width) => TRNavigationRow(
      compact: true,
      uiSize: size,
      disclosure: false,
      label: LoadingLine(width),
      revealActions: !mobile,
      trailing: mobile ? null : slot,
    );
    return LoadingRegion(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TRNavigationSection.heading(
            label: Text(context.l10n.homeProjects),
            action: TRSkeleton.iconAction(uiSize: size, animate: false),
          ),
          TRNavigationGroup(
            children: [
              TRNavigationRow(
                compact: true,
                uiSize: UnumSize.project(mobile: mobile),
                leading: const Icon(LucideIcons.folder),
                label: const LoadingLine(.58),
                description: const LoadingLine(.32),
                revealActions: !mobile,
                trailing: mobile
                    ? null
                    : const Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: TRLayoutGap.toolbar,
                        children: [slot, slot],
                      ),
              ),
              Padding(
                padding: ShellLayout.projectChildren,
                child: TRNavigationGroup(children: [row(.75), row(.46)]),
              ),
            ],
          ),
          TRNavigationSection.heading(label: Text(context.l10n.homeConversations)),
          TRNavigationGroup(
            children: [
              for (final w in const [.78, .63, .84, .53, .72]) row(w),
            ],
          ),
        ],
      ),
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
    required this.openConversation,
    required this.newChatOpen,
    required this.onGo,
    required this.onArchive,
    required this.onDelete,
    required this.archiveBusy,
    required this.onRename,
    required this.onDeleteProject,
  });

  final Project project;
  final AppSession session;
  final String environment;
  final List<ConversationSummary> conversations;
  final List<ConversationActivity> hiddenActivity;
  final String? openConversation;
  final bool newChatOpen;
  final ValueChanged<String> onGo;
  final bool Function(String) archiveBusy;
  final ValueChanged<ConversationSummary> onArchive;
  final ValueChanged<ConversationSummary> onDelete;
  final VoidCallback onRename;
  final VoidCallback onDeleteProject;

  @override
  State<_ProjectGroup> createState() => _ProjectGroupState();
}

class _ProjectGroupState extends State<_ProjectGroup> {
  bool _expanded = false;
  bool _menuOpen = false;

  void _setMenuOpen(bool open) {
    if (mounted && _menuOpen != open) setState(() => _menuOpen = open);
  }

  // Descendant menus use the implicit PageStorage key for scroll offsets.
  (Type, String) get _expansionKey => (_ProjectGroup, widget.project.id);

  bool get _active => widget.newChatOpen || widget.conversations.any((c) => c.id == widget.openConversation);

  @override
  void initState() {
    super.initState();
    final saved =
        PageStorage.maybeOf(context)?.readState(context, identifier: _expansionKey) as (bool, String?)?;
    _expanded = saved?.$1 == true || (_active && (saved == null || saved.$2 != widget.openConversation));
    if (_expanded) _load();
  }

  @override
  void didUpdateWidget(_ProjectGroup old) {
    super.didUpdateWidget(old);
    if (_active &&
        (old.openConversation != widget.openConversation ||
            old.newChatOpen != widget.newChatOpen ||
            !old.conversations.any((c) => c.id == widget.openConversation) && !widget.newChatOpen)) {
      _expanded = true;
      _load();
    }
  }

  Future<void> _load() async {
    try {
      await widget.session.expandProject(widget.project.id);
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() => _expanded = false);
      TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
    }
  }

  void _toggle() {
    setState(() => _expanded = !_expanded);
    if (_expanded) {
      _load();
    } else {
      widget.session.collapseProject(widget.project.id);
    }
    PageStorage.maybeOf(context)
        ?.writeState(context, (_expanded, widget.openConversation), identifier: _expansionKey);
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.project;
    final mobile = _mobile(context);
    final l = context.l10n;
    void newChat() => widget.onGo(Routes.project(p.id));
    final signal = _Signal.highest([
      ...widget.hiddenActivity,
      if (!_expanded)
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
    return TRNavigationGroup(
      children: [
        _ItemActions(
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
            expanded: _expanded,
            child: TRNavigationRow(
              compact: true,
              revealActions: !mobile,
              uiSize: UnumSize.project(mobile: mobile),
              leading: Icon(_expanded ? LucideIcons.folderOpen : LucideIcons.folder),
              keepActionsVisible: _menuOpen,
              // The folder has two actions. Use only the end (menu) slot for activity.
              actionPlaceholder: mobile
                  ? null
                  : signal == null
                  ? const SizedBox.shrink()
                  : Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: SizedBox.square(
                        dimension: TRControlMetrics.heightOf(UnumSize.desktopChrome),
                        child: Center(child: _ActivityMarker(signal)),
                      ),
                    ),
              label: _ActivityTitle(p.name, mobile ? signal : null),
              description: Text(widget.environment, maxLines: 1, overflow: TextOverflow.ellipsis),
              disclosure: false,
              onPressed: _toggle,
              selected: _active && (widget.newChatOpen || !_expanded),
              trailing: mobile
                  ? null
                  : Row(
                      spacing: TRLayoutGap.toolbar,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TRIconButton(
                          label: l.projectNewChat(p.name),
                          appearance: AppAction.auxiliary,
                          uiSize: UnumSize.desktopChrome,
                          icon: const Icon(LucideIcons.plus),
                          onPressed: newChat,
                        ),
                        TRMenu.icon(
                          icon: const Icon(LucideIcons.ellipsis),
                          label: l.projectOptions(p.name),
                          uiSize: UnumSize.desktopChrome,
                          menuChildren: actions,
                          onOpen: () => _setMenuOpen(true),
                          onClose: () => _setMenuOpen(false),
                        ),
                      ],
                    ),
            ),
          ),
        ),
        if (widget.conversations.isNotEmpty || widget.session.hasMoreConversations(p.id))
          TRDisclosureRegion(
            open: _expanded,
            child: Padding(
              padding: ShellLayout.projectChildren,
              child: TRNavigationGroup(
                children: [
                  for (final c in widget.conversations)
                    _ConversationRow(
                      key: ValueKey(c.id),
                      conversation: c,
                      activity: widget.session.activity[c.id],
                      selected: c.id == widget.openConversation,
                      onOpen: () => widget.onGo(Routes.conversation(c.id)),
                      onArchive: widget.archiveBusy(c.id) ? null : () => widget.onArchive(c),
                      onDelete: () => widget.onDelete(c),
                    ),
                  if (widget.session.hasMoreConversations(p.id)) _loadMore(context, widget.session, p.id),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

Widget _loadMore(BuildContext context, AppSession session, String? project) => TRNavigationRow(
  compact: true,
  uiSize: UnumSize.navigation(mobile: _mobile(context)),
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
    // Compact touch gestures still open the labelled action sheet.
    return TRContextMenu(
      skipTraversal: true,
      menuChildren: actions,
      onOpen: () => onMenuChanged?.call(true),
      onClose: () => onMenuChanged?.call(false),
      child: _mobile(context)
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
  (String, _Signal?, TurnPhase?, bool, bool, bool, bool, AppLocalizations)? _presentation;
  Widget? _row;

  void _setMenuOpen(bool open) {
    if (mounted && _menuOpen != open) setState(() => _menuOpen = open);
  }

  @override
  Widget build(BuildContext context) {
    final conversation = widget.conversation;
    final activity = widget.activity;
    final signal = _Signal.of(activity);
    final mobile = _mobile(context);
    final l = context.l10n;
    final presentation = (
      conversation.title,
      signal,
      activity?.phase,
      widget.selected,
      widget.onArchive != null,
      _menuOpen,
      mobile,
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
        revealActions: !mobile,
        uiSize: UnumSize.navigation(mobile: mobile),
        keepActionsVisible: _menuOpen,
        // Keep the menu mounted when activity starts or finishes.
        actionPlaceholder: mobile
            ? null
            : signal == null
            ? const SizedBox.shrink()
            : _ActivityMarker(signal, phase: activity?.phase),
        label: _ActivityTitle(conversation.title, mobile ? signal : null, phase: activity?.phase),
        selected: widget.selected,
        disclosure: false,
        onPressed: () => widget.onOpen(),
        trailing: mobile
            ? null
            : TRMenu.icon(
                icon: const Icon(LucideIcons.ellipsis),
                label: label,
                uiSize: UnumSize.desktopChrome,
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
      spacing: TRLayoutGap.caption,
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

class _Logo extends StatelessWidget {
  const _Logo();

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Container(
      width: TRControlMetrics.heightOf(UnumSize.desktopChrome),
      height: TRControlMetrics.heightOf(UnumSize.desktopChrome),
      decoration: BoxDecoration(color: colors.primary, borderRadius: const BorderRadius.all(TRRadii.large)),
      child: Icon(LucideIcons.sparkles, size: TRVisualSize.md.iconSize, color: colors.onPrimary),
    );
  }
}
