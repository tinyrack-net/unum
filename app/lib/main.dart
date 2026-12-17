import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'src/core_client.dart';
import 'src/pages/chat_page.dart';
import 'src/pages/connect_page.dart';
import 'src/pages/environments_page.dart';
import 'src/settings.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AgentApp());
}

class AgentApp extends StatelessWidget {
  const AgentApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'AGENT',
      debugShowCheckedModeBanner: false,
      theme: TinyrackTheme.light(),
      darkTheme: TinyrackTheme.dark(),
      home: const _Root(),
    );
  }
}

class _Root extends StatefulWidget {
  const _Root();

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> {
  final _settings = SettingsStore();
  CoreConfig? _config;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _settings.load().then(
      (c) => setState(() {
        _config = c;
        _loading = false;
      }),
    );
  }

  Future<void> _connect(CoreConfig config) async {
    await _settings.save(config);
    setState(() => _config = config);
  }

  Future<void> _disconnect() async {
    await _settings.clear();
    setState(() => _config = null);
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(body: Center(child: TRSpinner()));
    }
    final config = _config;
    if (config == null) {
      return ConnectPage(onConnect: _connect);
    }
    return _Home(config: config, onDisconnect: _disconnect);
  }
}

class _Home extends StatefulWidget {
  const _Home({required this.config, required this.onDisconnect});

  final CoreConfig config;
  final VoidCallback onDisconnect;

  @override
  State<_Home> createState() => _HomeState();
}

class _HomeState extends State<_Home> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    final pages = [
      ChatPage(config: widget.config),
      EnvironmentsPage(config: widget.config),
    ];
    final wide = MediaQuery.sizeOf(context).width >= 720;
    const destinations = [
      (Icons.chat_bubble_outline, 'Chat'),
      (Icons.dns_outlined, 'Environments'),
    ];
    final body = IndexedStack(index: _index, children: pages);
    if (wide) {
      return Scaffold(
        body: Row(
          children: [
            NavigationRail(
              selectedIndex: _index,
              onDestinationSelected: (i) => setState(() => _index = i),
              labelType: NavigationRailLabelType.all,
              trailing: Expanded(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 16),
                    child: IconButton(
                      tooltip: 'Disconnect',
                      icon: const Icon(Icons.logout),
                      onPressed: widget.onDisconnect,
                    ),
                  ),
                ),
              ),
              destinations: [
                for (final (icon, label) in destinations)
                  NavigationRailDestination(
                    icon: Icon(icon),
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
          for (final (icon, label) in destinations)
            NavigationDestination(icon: Icon(icon), label: label),
        ],
      ),
    );
  }
}
