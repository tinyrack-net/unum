import 'package:flutter_web_plugins/url_strategy.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'src/router.dart';
import 'src/session.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Real paths (/settings/devices) instead of #/ fragments. The server
  // answers every unknown path with index.html.
  usePathUrlStrategy();
  runApp(AgentApp(session: AppSession()..boot()));
}

class AgentApp extends StatefulWidget {
  const AgentApp({required this.session, super.key});

  final AppSession session;

  @override
  State<AgentApp> createState() => _AgentAppState();
}

class _AgentAppState extends State<AgentApp> {
  late final GoRouter _router = buildRouter(widget.session);

  @override
  void dispose() {
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'AGENT',
      debugShowCheckedModeBanner: false,
      theme: TinyrackTheme.light(),
      darkTheme: TinyrackTheme.dark(),
      routerConfig: _router,
      // One step above the design system's default: every field, select and
      // button is lg (40 px), so rows of mixed controls keep one height.
      builder: (context, child) => TRUiDensityScope(controlSize: TRUiSize.lg, child: child!),
    );
  }
}
