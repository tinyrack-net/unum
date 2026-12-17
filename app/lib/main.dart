import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'src/core_client.dart';
import 'src/pages/connect_page.dart';
import 'src/pages/home_page.dart';
import 'src/pages/login_page.dart';
import 'src/pages/setup_page.dart';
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

enum _Stage { loading, connect, setup, login, home, unreachable }

/// Boot flow:
/// 1. Pick the server: the stored URL, the page origin on the web, or ask.
/// 2. Ask the server for its status: not set up -> setup, no session -> login.
class _Root extends StatefulWidget {
  const _Root();

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> {
  final _settings = SettingsStore();
  _Stage _stage = _Stage.loading;
  CoreConfig? _config;
  ServerStatus? _status;
  String? _error;

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    final stored = await _settings.load();
    final origin = webOrigin();
    final config = stored ?? (origin != null ? CoreConfig(baseUrl: origin) : null);
    if (config == null) {
      setState(() => _stage = _Stage.connect);
      return;
    }
    await _open(config);
  }

  /// Checks the server and moves to the right stage.
  Future<void> _open(CoreConfig config) async {
    setState(() {
      _stage = _Stage.loading;
      _config = config;
      _error = null;
    });
    try {
      final status = await CoreApi(config).status();
      _status = status;
      if (!status.configured) {
        setState(() => _stage = _Stage.setup);
        return;
      }
      if (config.token == null) {
        setState(() => _stage = _Stage.login);
        return;
      }
      try {
        await CoreApi(config).envs();
      } on ApiException catch (e) {
        if (e.unauthorized) {
          await _settings.save(config.withToken(null));
          setState(() {
            _config = config.withToken(null);
            _stage = _Stage.login;
          });
          return;
        }
        // Other errors (e.g. env-hub down) must not block the app.
      }
      setState(() => _stage = _Stage.home);
    } on ApiException catch (e) {
      setState(() {
        _error = e.message;
        _stage = webOrigin() != null && config.baseUrl == webOrigin() ? _Stage.unreachable : _Stage.connect;
      });
    }
  }

  Future<void> _connected(CoreConfig config) async {
    await _settings.save(config);
    await _open(config);
  }

  Future<void> _signedIn(String token) async {
    final config = _config!.withToken(token);
    await _settings.save(config);
    setState(() {
      _config = config;
      _stage = _Stage.home;
    });
  }

  Future<void> _signOut() async {
    final config = _config!;
    try {
      await CoreApi(config).logout();
    } catch (_) {}
    await _settings.save(config.withToken(null));
    await _open(config.withToken(null));
  }

  Future<void> _changeServer() async {
    await _settings.clear();
    setState(() {
      _config = null;
      _stage = _Stage.connect;
    });
  }

  @override
  Widget build(BuildContext context) {
    final config = _config;
    return switch (_stage) {
      _Stage.loading => const Scaffold(body: Center(child: TRSpinner())),
      _Stage.connect => ConnectPage(
        initialUrl: config?.baseUrl,
        error: _error,
        onConnect: (url) => _connected(CoreConfig(baseUrl: CoreConfig.normalize(url))),
      ),
      _Stage.unreachable => Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: TRAlert(
              variant: TRStatusVariant.danger,
              title: const Text('Cannot reach the server'),
              description: Text(_error ?? ''),
              actions: [TRButton(onPressed: () => _open(config!), child: const Text('Retry'))],
            ),
          ),
        ),
      ),
      _Stage.setup => SetupPage(
        config: config!,
        status: _status!,
        onDone: _signedIn,
        onChangeServer: webOrigin() == null ? _changeServer : null,
      ),
      _Stage.login => LoginPage(
        config: config!,
        status: _status!,
        onSignedIn: _signedIn,
        onChangeServer: webOrigin() == null ? _changeServer : null,
      ),
      _Stage.home => HomePage(
        config: config!,
        serverName: _status?.name ?? 'AGENT',
        onSignOut: _signOut,
        onUnauthorized: () => _open(config.withToken(null)),
      ),
    };
  }
}
