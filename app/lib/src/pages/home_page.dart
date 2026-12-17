import 'package:material_ui/material_ui.dart';

import '../core_client.dart';
import 'chat_page.dart';
import 'environments_page.dart';
import 'settings_page.dart';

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
  int _index = 0;

  static const _destinations = [
    (Icons.chat_bubble_outline, Icons.chat_bubble, 'Chat'),
    (Icons.dns_outlined, Icons.dns, 'Environments'),
    (Icons.settings_outlined, Icons.settings, 'Settings'),
  ];

  @override
  Widget build(BuildContext context) {
    final pages = [
      ChatPage(config: widget.config),
      EnvironmentsPage(config: widget.config, onUnauthorized: widget.onUnauthorized),
      SettingsPage(config: widget.config, onSignOut: widget.onSignOut, onUnauthorized: widget.onUnauthorized),
    ];
    final body = IndexedStack(index: _index, children: pages);
    if (MediaQuery.sizeOf(context).width >= 760) {
      return Scaffold(
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: _index,
              onDestinationSelected: (i) => setState(() => _index = i),
              labelType: NavigationRailLabelType.all,
              leading: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Icon(Icons.auto_awesome, color: Theme.of(context).colorScheme.primary),
              ),
              destinations: [
                for (final (icon, selected, label) in _destinations)
                  NavigationRailDestination(
                    icon: Icon(icon),
                    selectedIcon: Icon(selected),
                    label: Text(label),
                  ),
              ],
            ),
            const VerticalDivider(width: 1),
            Expanded(child: body),
          ],
        ),
      );
    }
    return Scaffold(
      body: SafeArea(child: body),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (i) => setState(() => _index = i),
        destinations: [
          for (final (icon, selected, label) in _destinations)
            NavigationDestination(icon: Icon(icon), selectedIcon: Icon(selected), label: label),
        ],
      ),
    );
  }
}
