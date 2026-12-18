import 'package:agent_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../core_client.dart';
import 'feature.dart';

enum EnvdState { off, starting, running, failed }

/// The pairing and the user's decision are scoped to a server, not a login
/// token. A legacy, folder-limited opt-in is never consent to full access.
class ThisComputer extends ChangeNotifier {
  static const _legacy = 'device.this_computer';
  static String get envdPath =>
      p.join(p.dirname(Platform.resolvedExecutable), Platform.isWindows ? 'envd.exe' : 'envd');
  static bool get bundled => File(envdPath).existsSync();

  late SharedPreferences _prefs;
  CoreConfig? _config;
  String get _key => '$_legacy.full.${CoreConfig.normalize(_config!.baseUrl)}';
  bool? _choice;
  bool get needsConsent => bundled && _choice == null;
  bool get enabled => _choice == true;
  String? name;
  String? _token;
  EnvdState state = EnvdState.off;
  String? error;
  final List<String> log = [];
  Process? _proc;
  int _generation = 0;
  int _restarts = 0;
  Timer? _retry;

  Future<void> init(CoreConfig? stored) async {
    _prefs = await SharedPreferences.getInstance();
    final legacy = _prefs.getString(_legacy);
    if (legacy == null) return;
    if (stored != null) {
      final key = '$_legacy.full.${CoreConfig.normalize(stored.baseUrl)}';
      final old = jsonDecode(legacy) as Map;
      if (!_prefs.containsKey(key)) {
        await _prefs.setString(key, jsonEncode({'env': old['env'], 'token': old['token']}));
      }
    }
    await _prefs.remove(_legacy);
    await _prefs.remove('device.feature.this_computer');
  }

  void signedIn(CoreConfig config) {
    _config = config;
    final saved = jsonDecode(_prefs.getString(_key) ?? '{}') as Map;
    name = saved['env'] as String?;
    _token = saved['token'] as String?;
    _choice = saved['enabled'] as bool?;
    if (enabled && bundled && _token != null && name != null) unawaited(_start());
  }

  Future<void> signedOut() async {
    _config = null;
    _choice = null;
    name = _token = null;
    await stop();
  }

  static String environmentName(String hostname, Set<String> taken) {
    final slug = hostname
        .toLowerCase()
        .replaceAll(RegExp('[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    final base = slug.isEmpty ? 'computer' : slug.substring(0, min(40, slug.length));
    var candidate = base;
    for (var n = 2; taken.contains(candidate); n++) {
      final suffix = '-$n';
      candidate = base.substring(0, min(base.length, 40 - suffix.length)) + suffix;
    }
    return candidate;
  }

  /// Only called from a local UI action. Off keeps the pairing for next time.
  Future<void> setEnabled(bool on) async {
    final config = _config!;
    final key = _key;
    if (!on) await stop();
    if (on) {
      final api = CoreApi(config);
      final envs = await api.envs();
      if (_config != config) return;
      if (_token == null || !envs.any((e) => e.name == name && e.provider == 'node')) {
        final candidate = environmentName(Platform.localHostname, envs.map((e) => e.name).toSet());
        final created = await api.createEnv(name: candidate, provider: 'node');
        if (_config != config) return;
        if (created.pairingToken == null) {
          throw FeatureException(currentMessages.thisTheServerDidNotReturnAPairing);
        }
        name = candidate;
        _token = created.pairingToken;
      }
    }
    if (_config != config) return;
    await _prefs.setString(key, jsonEncode({'env': name, 'token': _token, 'enabled': on}));
    if (_config != config) return;
    _choice = on;
    if (on) {
      _restarts = 0;
      await _start();
    }
    notifyListeners();
  }

  Future<void> _start() async {
    if (!enabled || _proc != null || _config == null) return;
    final generation = ++_generation;
    state = EnvdState.starting;
    error = null;
    log.clear();
    notifyListeners();
    final base = Uri.parse(CoreConfig.normalize(_config!.baseUrl));
    final ws = base.replace(scheme: base.scheme == 'https' ? 'wss' : 'ws').toString();
    try {
      final proc = await Process.start(
        envdPath,
        ['--hub-url', ws, '--name', name!, '--mode', 'read-write', '--exit-with-stdin'],
        environment: {...Platform.environment}
          ..remove('ENVD_ROOTS')
          ..['ENVD_TOKEN'] = _token!,
        includeParentEnvironment: false,
      );
      if (generation != _generation) {
        proc.kill();
        return;
      }
      _proc = proc;
      void onLine(String line) {
        if (generation != _generation || line.trim().isEmpty) return;
        log.add(line);
        if (log.length > 200) log.removeAt(0);
        if (line.contains('session error:') || line.contains('hub closed the connection')) {
          state = EnvdState.failed;
          error = line.split('session error:').last.trim();
        } else if (line.contains('connected')) {
          state = EnvdState.running;
          error = null;
          _restarts = 0;
        }
        notifyListeners();
      }

      Future<void> drain(Stream<List<int>> stream) => stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .forEach(onLine);
      final output = Future.wait([drain(proc.stdout), drain(proc.stderr)]);
      unawaited(
        proc.exitCode.then((code) async {
          await output;
          if (generation != _generation) return;
          _proc = null;
          state = EnvdState.failed;
          error =
              log.where((l) => !l.startsWith('note:')).lastOrNull ??
              currentMessages.deviceEnvdStopped(code.toString());
          if (_restarts < 5) _retry = Timer(Duration(seconds: 2 << _restarts++), _start);
          notifyListeners();
        }),
      );
    } on ProcessException catch (e) {
      if (generation != _generation) return;
      state = EnvdState.failed;
      error = e.message;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    _generation++;
    _retry?.cancel();
    final proc = _proc;
    _proc = null;
    state = EnvdState.off;
    error = null;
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
    notifyListeners();
  }
}
