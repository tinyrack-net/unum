import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../router.dart';
import '../session.dart';
import '../settings.dart';

/// Signed-in chrome: the main sidebar (new chat, conversations, settings at
/// the bottom) beside the routed content. On phones the sidebar is a drawer
/// opened by [menuButton].
class HomeShell extends StatefulWidget {
  const HomeShell({required this.session, required this.location, required this.child, super.key});

  final AppSession session;
  final String location;
  final Widget child;

  /// Opens the drawer on phones; hidden where the sidebar is visible.
  static const menuButton = TRAppShellTrigger(icon: Icon(LucideIcons.menu), label: 'Open navigation');

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  final _shell = TRAppShellController();

  // The shell lays the main pane out in a different tree below and above its
  // breakpoint. A global key moves the routed content instead of rebuilding
  // it, so a resize keeps the conversation, the draft and the socket.
  final _mainKey = GlobalKey(debugLabel: 'main');

  @override
  void dispose() {
    _shell.dispose();
    super.dispose();
  }

  void _go(String location) {
    _shell.closeMobileNavigation();
    context.go(location);
  }

  @override
  Widget build(BuildContext context) {
    return TRAppShell(
      controller: _shell,
      // Tablets (768-1023 px) keep the sidebar; phones get the drawer.
      breakpoint: TRAppShellBreakpoint.sm,
      layout: TRAppShellLayout.sidebarFirst,
      sidebar: TRAppShellSidebar(
        scroll: false,
        child: ListenableBuilder(
          listenable: widget.session,
          builder: (context, _) => _Sidebar(session: widget.session, location: widget.location, onGo: _go),
        ),
      ),
      main: TRAppShellMain(
        child: KeyedSubtree(key: _mainKey, child: widget.child),
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({required this.session, required this.location, required this.onGo});

  final AppSession session;
  final String location;
  final ValueChanged<String> onGo;

  String? get _openConversation {
    final segments = Uri.parse(location).pathSegments;
    return segments.length == 2 && segments.first == 'c' ? segments[1] : null;
  }

  Future<void> _delete(BuildContext context, ConversationSummary c) async {
    final confirmed = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: const Text('Delete this conversation?'),
        description: Text('“${c.title}” will be deleted for every device. This cannot be undone.'),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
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
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(e.message)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final conversations = session.conversations;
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
                    session.status?.name ?? 'AGENT',
                    variant: TRTextVariant.headingSm,
                    truncate: true,
                  ),
                ),
                const TRAppShellClose(icon: Icon(LucideIcons.x), label: 'Close navigation'),
              ],
            ),
          ),
        ),
        const TRSeparator(variant: TRSeparatorVariant.muted),
        Padding(
          padding: const EdgeInsets.fromLTRB(inset, inset, inset, 0),
          child: TRNavigationRow(
            leading: const Icon(LucideIcons.squarePen),
            label: const Text('New chat'),
            disclosure: false,
            selected: location == Routes.chat,
            onPressed: () => onGo(Routes.chat),
          ),
        ),
        // Same start as a row's label edge: row inset plus its own padding.
        const Padding(
          padding: EdgeInsets.fromLTRB(
            inset + TRSpacing.medium,
            TRSpacing.large,
            inset + TRSpacing.medium,
            TRSpacing.small,
          ),
          child: TRText('Conversations', variant: TRTextVariant.label, color: TRTextColor.muted),
        ),
        Expanded(
          child: conversations == null
              ? const Center(child: TRSpinner())
              : conversations.isEmpty
              ? const Padding(
                  padding: EdgeInsets.symmetric(horizontal: inset + TRSpacing.medium),
                  child: TRText(
                    'No conversations yet.',
                    variant: TRTextVariant.bodySm,
                    color: TRTextColor.muted,
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(inset, 0, inset, inset),
                  itemCount: conversations.length,
                  separatorBuilder: (_, _) => const SizedBox(height: TRSpacing.extraSmall),
                  itemBuilder: (context, i) {
                    final c = conversations[i];
                    return _ConversationRow(
                      conversation: c,
                      selected: c.id == open,
                      onOpen: () => onGo(Routes.conversation(c.id)),
                      onDelete: () => _delete(context, c),
                    );
                  },
                ),
        ),
        const TRSeparator(variant: TRSeparatorVariant.muted),
        Padding(
          padding: const EdgeInsets.all(inset),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: TRSpacing.extraSmall,
            children: [
              TRNavigationRow(
                leading: const Icon(LucideIcons.settings),
                label: const Text('Settings'),
                disclosure: false,
                selected: inSettings,
                onPressed: () => onGo(Routes.settings),
              ),
              if (webOrigin() == null && session.config != null)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: TRSpacing.medium),
                  child: TRText(
                    CoreConfig.normalize(session.config!.baseUrl),
                    variant: TRTextVariant.caption,
                    color: TRTextColor.muted,
                    truncate: true,
                  ),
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
          child: const Text('Delete'),
        ),
      ],
      child: TRNavigationRow(
        label: Text(conversation.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        selected: selected,
        disclosure: false,
        onPressed: onOpen,
        trailing: TRMenu.icon(
          icon: const Icon(LucideIcons.ellipsis),
          label: 'Options for ${conversation.title}',
          uiSize: TRUiSize.sm,
          menuChildren: [
            TRMenuItem(
              leadingIcon: const Icon(LucideIcons.trash2),
              onPressed: onDelete,
              child: const Text('Delete'),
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
