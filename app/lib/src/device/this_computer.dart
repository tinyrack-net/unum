import 'package:agent_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show IconData;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../core_client.dart';
import 'feature.dart';

/// How the assistant may use this computer. Set only here, on the computer
/// itself: envd enforces it and nothing remote can raise it.
class ThisComputerConfig {
  const ThisComputerConfig({
    required this.env,
    required this.token,
    required this.readWrite,
    required this.roots,
  });

  /// Environment name on the server.
  final String env;

  /// envd's environment token (the pairing token), kept on this computer.
  final String token;
  final bool readWrite;

  /// Folders the assistant may use. Empty is not allowed (the whole disk).
  final List<String> roots;

  Map<String, Object?> toJson() => {'env': env, 'token': token, 'read_write': readWrite, 'roots': roots};

  static ThisComputerConfig? fromJson(Map<String, dynamic>? j) => j == null
      ? null
      : ThisComputerConfig(
          env: j['env'] as String,
          token: j['token'] as String,
          readWrite: j['read_write'] as bool? ?? false,
          roots: (j['roots'] as List? ?? const []).cast<String>(),
        );

  ThisComputerConfig copyWith({bool? readWrite, List<String>? roots}) => ThisComputerConfig(
    env: env,
    token: token,
    readWrite: readWrite ?? this.readWrite,
    roots: roots ?? this.roots,
  );
}

enum EnvdState { off, starting, running, failed }

/// Runs the bundled envd as a child process while the app runs, so the
/// assistant can work on this computer. It dials the same server address as
/// the app (core relays it to env-hub).
class ThisComputer extends ChangeNotifier {
  ThisComputer({required this.config});

  /// The app's server connection (address and session).
  final CoreConfig Function() config;

  static const _key = 'device.this_computer';

  ThisComputerConfig? settings;
  EnvdState state = EnvdState.off;
  String? error;
  final List<String> log = [];

  Process? _proc;
  bool _wanted = false;
  int _restarts = 0;
  Timer? _retry;

  /// envd beside the app executable.
  static String get envdPath =>
      p.join(p.dirname(Platform.resolvedExecutable), Platform.isWindows ? 'envd.exe' : 'envd');

  static bool get bundled => File(envdPath).existsSync();

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    settings = raw == null ? null : ThisComputerConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    notifyListeners();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    final s = settings;
    if (s == null) {
      await prefs.remove(_key);
    } else {
      await prefs.setString(_key, jsonEncode(s.toJson()));
    }
  }

  /// Registers this computer on the server as a `node` environment.
  Future<void> register({required String name, required bool readWrite, required List<String> roots}) async {
    if (roots.isEmpty) throw FeatureException(currentMessages.thisChooseAtLeastOneFolderTheAssistant);
    final created = await CoreApi(config()).createEnv(name: name, provider: 'node');
    final token = created.pairingToken;
    if (token == null) throw FeatureException(currentMessages.thisTheServerDidNotReturnAPairing);
    settings = ThisComputerConfig(env: name, token: token, readWrite: readWrite, roots: roots);
    await _save();
    notifyListeners();
  }

  /// Changes mode or folders; envd restarts with them.
  Future<void> update({bool? readWrite, List<String>? roots}) async {
    final s = settings;
    if (s == null) return;
    if (roots != null && roots.isEmpty) throw FeatureException(currentMessages.thisKeepAtLeastOneFolder);
    settings = s.copyWith(readWrite: readWrite, roots: roots);
    await _save();
    notifyListeners();
    if (_wanted) {
      await stop();
      await start();
    }
  }

  /// Stops envd and removes the environment from the server.
  Future<void> unregister() async {
    await stop();
    final s = settings;
    if (s != null) {
      try {
        await CoreApi(config()).deleteEnv(s.env);
      } on ApiException catch (e) {
        if (e.status != 404) rethrow;
      }
    }
    settings = null;
    await _save();
    notifyListeners();
  }

  Future<void> start() async {
    _wanted = true;
    if (_proc != null) return;
    final s = settings;
    if (s == null || !bundled) return;
    state = EnvdState.starting;
    error = null;
    notifyListeners();
    final hub = Uri.parse(CoreConfig.normalize(config().baseUrl));
    final ws = hub.replace(scheme: hub.scheme == 'https' ? 'wss' : 'ws', path: '', query: null).toString();
    try {
      final proc = await Process.start(
        envdPath,
        [
          '--hub-url',
          ws.endsWith('/') ? ws.substring(0, ws.length - 1) : ws,
          '--name',
          s.env,
          '--mode',
          s.readWrite ? 'read-write' : 'read-only',
          for (final r in s.roots) ...['--root', r],
        ],
        environment: {'ENVD_TOKEN': s.token},
      );
      _proc = proc;
      void onLine(String line) {
        log.add(line);
        if (log.length > 200) log.removeAt(0);
        if (line.contains('connected')) {
          state = EnvdState.running;
          _restarts = 0;
        }
        notifyListeners();
      }

      proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(onLine);
      proc.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen(onLine);
      unawaited(
        proc.exitCode.then((code) {
          _proc = null;
          if (!_wanted) {
            state = EnvdState.off;
          } else {
            // envd reconnects by itself; an exit means it could not run
            // (bad token, folder gone). Retry a few times, slower each time.
            state = EnvdState.failed;
            error = log.isEmpty ? currentMessages.deviceEnvdStopped(code.toString()) : log.last;
            if (_restarts < 5) {
              _retry = Timer(Duration(seconds: 2 << _restarts++), start);
            }
          }
          notifyListeners();
        }),
      );
    } on ProcessException catch (e) {
      state = EnvdState.failed;
      error = e.message;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    _wanted = false;
    _retry?.cancel();
    final proc = _proc;
    _proc = null;
    if (proc != null) {
      proc.kill();
      await proc.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          proc.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
    }
    state = EnvdState.off;
    notifyListeners();
  }
}

/// The settings row for [ThisComputer]. Turning it on runs envd; setup
/// (name, mode, folders) happens on the page.
class ThisComputerFeature extends PlatformFeature {
  ThisComputerFeature(this.computer);

  final ThisComputer computer;

  @override
  String get id => 'this_computer';

  @override
  String get title => currentMessages.thisUseThisComputer;

  @override
  String get description => currentMessages.thisTheAssistantCanWorkInFoldersYou;

  @override
  IconData get icon => LucideIcons.monitor;

  @override
  String? get unsupportedReason => currentMessages.thisThisBuildOfAGENTDoesNotInclude;

  @override
  Future<bool> isSupported() async => ThisComputer.bundled;

  @override
  Future<bool> setEnabled(bool enabled) async {
    if (enabled && computer.settings == null) {
      throw FeatureException(currentMessages.thisSetUpThisComputerBelowFirst);
    }
    await apply(enabled);
    return enabled;
  }

  @override
  Future<void> apply(bool enabled) => enabled ? computer.start() : computer.stop();
}
