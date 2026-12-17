import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_page.dart';
import '../core_client.dart';
import 'environments_page.dart';
import 'settings_page.dart';

enum _Section { chat, environments, settings }

/// Signed-in shell: sidebar on wide screens, drawer behind a menu button on
/// narrow ones. Pages stay alive while switching so the chat keeps its state.
class HomePage extends StatefulWidget {
  const HomePage({
    required this.config,
    required this.serverName,
    required this.onSignOut,
    required this.onUnauthorized,
    super.key,
  });

  final CoreConfig config;
  final String serverName;
  final VoidCallback onSignOut;
  final VoidCallback onUnauthorized;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _shell = TRAppShellController();
  _Section _section = _Section.chat;

  // The shell lays the main pane out in a different tree below and above its
  // breakpoint. Global keys move the pages instead of rebuilding them, so a
  // window resize keeps the conversation, the draft and the connection.
  final _pagesKey = GlobalKey(debugLabel: 'pages');
  final _chatKey = GlobalKey(debugLabel: 'chat');
  final _envsKey = GlobalKey(debugLabel: 'environments');
  final _settingsKey = GlobalKey(debugLabel: 'settings');

  static const _items = [
    (_Section.chat, LucideIcons.messageSquare, 'Chat'),
    (_Section.environments, LucideIcons.server, 'Environments'),
    (_Section.settings, LucideIcons.settings, 'Settings'),
  ];

  @override
  void dispose() {
    _shell.dispose();
    super.dispose();
  }

  void _go(_Section s) {
    setState(() => _section = s);
    _shell.closeMobileNavigation();
  }

  @override
  Widget build(BuildContext context) {
    // Shown only on narrow screens, where the sidebar becomes a drawer.
    const menu = TRAppShellTrigger(icon: Icon(LucideIcons.menu), label: 'Open navigation');
    return TRAppShell(
      controller: _shell,
      // Tablets (768-1023 px) keep the sidebar; phones get the drawer.
      breakpoint: TRAppShellBreakpoint.sm,
      layout: TRAppShellLayout.sidebarFirst,
      sidebar: TRAppShellSidebar(
        scroll: false,
        width: 240,
        child: _Sidebar(
          serverName: widget.serverName,
          serverUrl: CoreConfig.normalize(widget.config.baseUrl),
          items: _items,
          selected: _section,
          onSelect: _go,
        ),
      ),
      main: TRAppShellMain(
        child: IndexedStack(
          key: _pagesKey,
          index: _section.index,
          children: [
            ChatPage(key: _chatKey, config: widget.config, leading: menu),
            EnvironmentsPage(
              key: _envsKey,
              config: widget.config,
              onUnauthorized: widget.onUnauthorized,
              leading: menu,
            ),
            SettingsPage(
              key: _settingsKey,
              config: widget.config,
              onSignOut: widget.onSignOut,
              onUnauthorized: widget.onUnauthorized,
              leading: menu,
            ),
          ],
        ),
      ),
    );
  }
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({
    required this.serverName,
    required this.serverUrl,
    required this.items,
    required this.selected,
    required this.onSelect,
  });

  final String serverName;
  final String serverUrl;
  final List<(_Section, IconData, String)> items;
  final _Section selected;
  final ValueChanged<_Section> onSelect;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Padding(
      padding: const EdgeInsets.all(TRSpacing.medium),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(TRSpacing.small, TRSpacing.extraSmall, 0, TRSpacing.large),
            child: Row(
              spacing: TRSpacing.small,
              children: [
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: colors.primary,
                    borderRadius: const BorderRadius.all(TRRadii.large),
                  ),
                  child: Icon(LucideIcons.sparkles, size: 16, color: colors.onPrimary),
                ),
                Expanded(child: TRText(serverName, variant: TRTextVariant.headingSm, truncate: true)),
                const TRAppShellClose(icon: Icon(LucideIcons.x), label: 'Close navigation'),
              ],
            ),
          ),
          for (final (section, icon, label) in items)
            Padding(
              padding: const EdgeInsets.only(bottom: TRSpacing.extraSmall),
              child: TRNavigationRow(
                leading: Icon(icon),
                label: Text(label),
                selected: section == selected,
                onPressed: () => onSelect(section),
              ),
            ),
          const Spacer(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: TRSpacing.small),
            child: Row(
              spacing: TRSpacing.small,
              children: [
                Icon(LucideIcons.globe, size: 14, color: colors.textMuted),
                Expanded(
                  child: TRText(
                    serverUrl,
                    variant: TRTextVariant.caption,
                    color: TRTextColor.muted,
                    truncate: true,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
