import '../queries.dart';

import 'dart:async';

import 'package:flutter/gestures.dart' show DragStartBehavior, PointerDeviceKind;
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../router.dart';
import '../loading.dart';
import '../widgets.dart';
import '../l10n/localization.dart';
import '../session.dart';
import 'project_dialog.dart';

/// Signed-in chrome: the main sidebar (new chat, conversations, settings at
/// the bottom) beside the routed content. On phones the sidebar is a drawer
/// opened by [menuButton] or a rightward swipe.
class HomeShell extends StatefulWidget {
  const HomeShell({required this.session, required this.location, required this.child, super.key});

  final AppSession session;
  final String location;
  final Widget child;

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
    } else {
      context.go(location);
    }
  }

  /// Opens the phone drawer or toggles the desktop sidebar.
  static Widget get menuButton => Builder(
    builder: (context) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        TRAppShellTrigger(icon: Icon(LucideIcons.menu), label: context.l10n.homeOpenNavigation),
        TRAppShellSidebarToggle(icon: Icon(LucideIcons.panelLeft), label: context.l10n.homeToggleSidebar),
      ],
    ),
  );

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  final _shell = TRAppShellController();
  double _swipeStart = 0;
  Timer? _poll;
  int _unread = 0;
  String _returnLocation = Routes.chat;

  @override
  void didUpdateWidget(HomeShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.location.startsWith(Routes.settings) && widget.location.startsWith(Routes.settings)) {
      _returnLocation = oldWidget.location;
    }
  }

  @override
  void initState() {
    super.initState();
    _refreshUnread();
  }

  Future<void> _refreshUnread() async {
    try {
      final count = await widget.session.queries.fetch(Queries.unreadSchedules);
      if (mounted && count != _unread) setState(() => _unread = count);
    } on ApiException {
      // Offline: retry on the next poll.
    } finally {
      if (mounted) _poll = Timer(const Duration(seconds: 15), _refreshUnread);
    }
  }

  // The shell lays the main pane out in a different tree below and above its
  // breakpoint. A global key moves the routed content instead of rebuilding
  // it, so a resize keeps the conversation, the draft and the socket.
  final _mainKey = GlobalKey(debugLabel: 'main');

  @override
  void dispose() {
    _poll?.cancel();
    _shell.dispose();
    super.dispose();
  }

  void _go(String location) {
    _shell.closeMobileNavigation();
    context.go(location);
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.location == Routes.settings || widget.location.startsWith('${Routes.settings}/');
    // Match TRAppShellBreakpoint.sm (not TRBreakpoints.small, which is 640).
    final swipeEnabled = !settings && MediaQuery.sizeOf(context).width < 768;
    return TRAppShell(
      chrome: settings ? TRAppShellChrome.standalone : TRAppShellChrome.app,
      loadingLabel: context.l10n.homeLoadingPage,
      controller: _shell,
      // Tablets (768-1023 px) keep the sidebar; phones get the drawer.
      breakpoint: TRAppShellBreakpoint.sm,
      layout: TRAppShellLayout.sidebarFirst,
      onSidebarModeChanged: (_) => setState(() {}),
      sidebar: TRAppShellSidebar(
        // Keep the contents at full width even during the collapse animation.
        width: 272,
        muted: true,
        collapsed: _shell.sidebarMode == TRAppShellSidebarMode.rail,
        scroll: false,
        child: ListenableBuilder(
          listenable: widget.session,
          builder: (context, _) =>
              _Sidebar(unread: _unread, session: widget.session, location: widget.location, onGo: _go),
        ),
      ),
      main: TRAppShellMain(
        viewportLabel: context.l10n.homeContent,
        child: GestureDetector(
          key: _mainKey,
          behavior: HitTestBehavior.translucent,
          excludeFromSemantics: true,
          supportedDevices: const {PointerDeviceKind.touch},
          dragStartBehavior: DragStartBehavior.down,
          onHorizontalDragStart: swipeEnabled ? (details) => _swipeStart = details.globalPosition.dx : null,
          onHorizontalDragEnd: swipeEnabled
              ? (details) {
                  if (details.globalPosition.dx - _swipeStart >= 64) _shell.openMobileNavigation();
                }
              : null,
          child: widget.child,
        ),
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  final int unread;
  const _Sidebar({required this.unread, required this.session, required this.location, required this.onGo});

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
    final p = await showTRDialog<Project>(
      context: context,
      builder: (_) => NewProjectDialog(session: session),
    );
    if (p != null) onGo(Routes.project(p.id));
  }

  Future<void> _renameProject(BuildContext context, Project p) async {
    final name = TextEditingController(text: p.name);
    final ok = await showTRDialog<bool>(
      context: context,
      builder: (context) => TRDialog(
        title: Text(context.l10n.homeRenameProject),
        content: TRTextField(label: context.l10n.commonName, controller: name, autofocus: true),
        actions: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: TRSpacing.small,
          children: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.l10n.commonCancel),
            ),
            TRButton(
              intent: TRIntent.primary,
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.l10n.homeRename),
            ),
          ],
        ),
      ),
    );
    if (ok == true && name.text.trim().isNotEmpty) {
      try {
        await session.renameProject(p.id, name.text.trim());
      } on ApiException catch (e) {
        if (context.mounted) {
          snack(context, e.message, error: true);
        }
      }
    }
    name.dispose();
  }

  Future<void> _deleteProject(BuildContext context, Project p) async {
    final count = session.conversations?.where((c) => c.project == p.id).length ?? 0;
    final confirmed = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.commonDeletePrompt(p.name.toString())),
        description: Text(context.l10n.projectDeleteConsequences(count, p.path.toString())),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.commonDelete),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final open =
        _openProject == p.id ||
        (session.conversations?.any((c) => c.id == _openConversation && c.project == p.id) ?? false);
    try {
      await session.deleteProject(p.id);
      if (open && context.mounted) onGo(Routes.chat);
    } on ApiException catch (e) {
      if (context.mounted) {
        snack(context, e.message, error: true);
      }
    }
  }

  Future<void> _delete(BuildContext context, ConversationSummary c) async {
    final confirmed = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.homeDeleteThisConversation),
        description: Text(context.l10n.chatDeleteConsequences(c.title.toString())),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.commonDelete),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final wasOpen = _openConversation == c.id;
    try {
      await session.deleteConversation(c.id);
      if (wasOpen && context.mounted) onGo(Routes.chat);
    } on ApiException catch (e) {
      if (context.mounted) {
        snack(context, e.message, error: true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final conversations = session.conversations;
    final projects = session.projects ?? const <Project>[];
    final open = _openConversation;
    final inSettings = location == Routes.settings || location.startsWith('${Routes.settings}/');
    // One inset for every block, so the brand, the rows, the section label
    // and the footer share a left edge. The brand bar stands at the pane
    // header height, so its rule and the header rules beside it line up.
    const inset = TRSpacing.medium;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ConstrainedBox(
          constraints: BoxConstraints(minHeight: TRPaneHeader.restingHeightOf(context)),
          child: Padding(
            // The logo lines up with the row icons below; the close button
            // keeps the same end inset as the pane header's controls.
            padding: const EdgeInsetsDirectional.fromSTEB(
              inset + TRSpacing.medium,
              TRSpacing.small,
              inset,
              TRSpacing.small,
            ),
            child: Row(
              spacing: TRSpacing.medium,
              children: [
                const _Logo(),
                Expanded(
                  child: TRText(
                    session.status?.name ?? 'Unum',
                    variant: TRTextVariant.headingSm,
                    truncate: true,
                  ),
                ),
                TRAppShellClose(icon: Icon(LucideIcons.x), label: context.l10n.homeCloseNavigation),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(inset, inset, inset, 0),
          child: TRNavigationRow(
            leading: const Icon(LucideIcons.squarePen),
            label: Text(context.l10n.chatNewConversation),
            disclosure: false,
            selected: location == Routes.chat,
            onPressed: () => onGo(Routes.chat),
          ),
        ),
        Expanded(
          child: conversations == null
              ? session.conversationError == null
                    ? const SidebarLoading()
                    : ListView(
                        padding: const EdgeInsets.all(inset),
                        children: [
                          ErrorAlert(session.conversationError!),
                          TRButton(
                            onPressed: session.refreshConversations,
                            child: Text(context.l10n.routerRetry),
                          ),
                        ],
                      )
              : ListView(
                  padding: const EdgeInsets.fromLTRB(inset, 0, inset, inset),
                  children: [
                    _SectionLabel(
                      context.l10n.homeProjects,
                      action: projects.isEmpty
                          ? null
                          : TRIconButton(
                              icon: const Icon(LucideIcons.folderPlus),
                              label: context.l10n.homeNewProject,
                              appearance: TRAppearance.ghost,
                              uiSize: secondaryActionSize(context),
                              onPressed: () => _newProject(context),
                            ),
                    ),
                    if (projects.isEmpty)
                      TRNavigationRow(
                        leading: const Icon(LucideIcons.folderPlus),
                        label: Text(context.l10n.homeNewProject),
                        disclosure: false,
                        onPressed: () => _newProject(context),
                      ),
                    if (projects.isNotEmpty)
                      TRNavigationGroup(
                        children: [
                          for (final p in projects)
                            _ProjectGroup(
                              project: p,
                              environment: session.environmentName(p.env),
                              conversations: conversations.where((c) => c.project == p.id).toList(),
                              openConversation: open,
                              newChatOpen: _openProject == p.id,
                              onGo: onGo,
                              onDelete: (c) => _delete(context, c),
                              onRename: () => _renameProject(context, p),
                              onDeleteProject: () => _deleteProject(context, p),
                            ),
                        ],
                      ),
                    const SizedBox(height: TRSpacing.large),
                    const TRSeparator(),
                    _SectionLabel(context.l10n.homeConversations),
                    if (!conversations.any((c) => c.project == null))
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: TRSpacing.medium),
                        child: TRText(
                          context.l10n.homeNoConversationsYet,
                          variant: TRTextVariant.bodySm,
                          color: TRTextColor.muted,
                        ),
                      ),
                    for (final c in conversations.where((c) => c.project == null)) ...[
                      _ConversationRow(
                        conversation: c,
                        selected: c.id == open,
                        onOpen: () => onGo(Routes.conversation(c.id)),
                        onDelete: () => _delete(context, c),
                      ),
                      const SizedBox(height: TRSpacing.extraSmall),
                    ],
                  ],
                ),
        ),
        Padding(
          padding: const EdgeInsets.all(inset),
          child: TRNavigationGroup(
            children: [
              if (unread > 0)
                TRNavigationRow(
                  leading: const Icon(LucideIcons.bell),
                  label: Text(context.l10n.scheduleUpdates((unread).toString())),
                  disclosure: false,
                  onPressed: () => onGo('/settings/scheduled-tasks'),
                ),
              TRNavigationRow(
                leading: const Icon(LucideIcons.settings),
                label: Text(context.l10n.settingsTitle),
                disclosure: false,
                selected: inSettings,
                onPressed: () => onGo(Routes.settings),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class SidebarLoading extends StatelessWidget {
  const SidebarLoading({super.key});

  @override
  Widget build(BuildContext context) => LoadingRegion(
    child: ListView(
      primary: false,
      padding: const EdgeInsets.symmetric(horizontal: TRSpacing.medium),
      children: [
        _SectionLabel(
          context.l10n.homeProjects,
          action: LoadingSlot(
            TRIconButton(
              icon: Icon(LucideIcons.folderPlus),
              onPressed: null,
              label: '',
              uiSize: secondaryActionSize(context),
            ),
          ),
        ),
        const TRNavigationRow(leading: Icon(LucideIcons.folder), label: LoadingLine(.58)),
        const Padding(
          padding: EdgeInsetsDirectional.only(start: TRSpacing.extraLarge),
          child: LoadingRows(widths: [.75, .46]),
        ),
        _SectionLabel(context.l10n.homeConversations),
        for (final width in const [.78, .63, .84, .53, .72]) ...[
          TRNavigationRow(
            label: LoadingLine(width),
            trailing: LoadingSlot(
              TRIconButton(
                icon: Icon(LucideIcons.ellipsis),
                onPressed: null,
                label: '',
                uiSize: secondaryActionSize(context),
              ),
            ),
          ),
          const SizedBox(height: TRSpacing.extraSmall),
        ],
      ],
    ),
  );
}

/// A sidebar section title, aligned with the row labels.
class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text, {this.action});

  final String text;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(TRSpacing.medium, TRSpacing.large, 0, TRSpacing.small),
    child: Row(
      children: [
        Expanded(child: TRText(text, variant: TRTextVariant.headingSm)),
        ?action,
      ],
    ),
  );
}

/// One project: a header row that opens a new chat in it and folds its
/// conversations, which are listed below it.
class _ProjectGroup extends StatefulWidget {
  const _ProjectGroup({
    required this.project,
    required this.environment,
    required this.conversations,
    required this.openConversation,
    required this.newChatOpen,
    required this.onGo,
    required this.onDelete,
    required this.onRename,
    required this.onDeleteProject,
  });

  final Project project;
  final String environment;
  final List<ConversationSummary> conversations;
  final String? openConversation;
  final bool newChatOpen;
  final ValueChanged<String> onGo;
  final ValueChanged<ConversationSummary> onDelete;
  final VoidCallback onRename;
  final VoidCallback onDeleteProject;

  @override
  State<_ProjectGroup> createState() => _ProjectGroupState();
}

class _ProjectGroupState extends State<_ProjectGroup> {
  late bool _expanded =
      widget.newChatOpen || widget.conversations.any((c) => c.id == widget.openConversation);

  @override
  void didUpdateWidget(_ProjectGroup old) {
    super.didUpdateWidget(old);
    // Opening one of its chats from elsewhere unfolds the project.
    if (!_expanded &&
        (widget.newChatOpen || widget.conversations.any((c) => c.id == widget.openConversation))) {
      _expanded = true;
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.project;
    return TRNavigationGroup(
      children: [
        TRNavigationRow(
          leading: Icon(_expanded ? LucideIcons.folderOpen : LucideIcons.folder),
          label: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          description: Text(widget.environment, maxLines: 1, overflow: TextOverflow.ellipsis),
          disclosure: false,
          onPressed: () => setState(() => _expanded = !_expanded),
          selected: widget.newChatOpen,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TRIconButton(
                label: context.l10n.projectNewChat(p.name.toString()),
                appearance: TRAppearance.ghost,
                uiSize: secondaryActionSize(context),
                icon: const Icon(LucideIcons.plus),
                onPressed: () => widget.onGo(Routes.project(p.id)),
              ),
              TRMenu.icon(
                icon: const Icon(LucideIcons.ellipsis),
                label: context.l10n.projectOptions(p.name.toString()),
                uiSize: secondaryActionSize(context),
                menuChildren: [
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.pencil),
                    onPressed: widget.onRename,
                    child: Text(context.l10n.homeRename),
                  ),
                  TRMenuItem(
                    leadingIcon: const Icon(LucideIcons.trash2),
                    onPressed: widget.onDeleteProject,
                    child: Text(context.l10n.homeDeleteProject),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (_expanded && widget.conversations.isNotEmpty)
          Padding(
            padding: const EdgeInsetsDirectional.only(start: TRSpacing.large),
            child: TRNavigationGroup(
              children: [
                for (final c in widget.conversations)
                  _ConversationRow(
                    conversation: c,
                    selected: c.id == widget.openConversation,
                    onOpen: () => widget.onGo(Routes.conversation(c.id)),
                    onDelete: () => widget.onDelete(c),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _ConversationRow extends StatelessWidget {
  const _ConversationRow({
    required this.conversation,
    required this.selected,
    required this.onOpen,
    required this.onDelete,
  });

  final ConversationSummary conversation;
  final bool selected;
  final VoidCallback onOpen;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    return TRContextMenu(
      menuChildren: [
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.trash2),
          onPressed: onDelete,
          child: Text(context.l10n.commonDelete),
        ),
      ],
      child: TRNavigationRow(
        label: Text(conversation.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        selected: selected,
        disclosure: false,
        onPressed: onOpen,
        trailing: TRMenu.icon(
          icon: const Icon(LucideIcons.ellipsis),
          label: context.l10n.commonOptions(conversation.title.toString()),
          uiSize: secondaryActionSize(context),
          menuChildren: [
            TRMenuItem(
              leadingIcon: const Icon(LucideIcons.trash2),
              onPressed: onDelete,
              child: Text(context.l10n.commonDelete),
            ),
          ],
        ),
      ),
    );
  }
}

class _Logo extends StatelessWidget {
  const _Logo();

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Container(
      width: TRControlMetrics.heightOf(TRUiSize.md),
      height: TRControlMetrics.heightOf(TRUiSize.md),
      decoration: BoxDecoration(color: colors.primary, borderRadius: const BorderRadius.all(TRRadii.large)),
      child: Icon(
        LucideIcons.sparkles,
        size: TRControlMetrics.iconSizeOf(TRUiSize.md),
        color: colors.onPrimary,
      ),
    );
  }
}
