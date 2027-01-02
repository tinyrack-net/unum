import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'mcp_store.dart';

import 'package:shared_preferences/shared_preferences.dart';

import '../core_client.dart';
import '../local_scope.dart';
import 'wsl_discovery.dart';

enum EnvdState { off, starting, running, failed }

/// Pairings, consent and WSL choices belong to a single account. Never adopt
/// old server-only grants: their owner cannot be determined.
class ThisComputer extends ChangeNotifier {
  static String get envdPath =>
      p.join(p.dirname(Platform.resolvedExecutable), Platform.isWindows ? 'envd.exe' : 'envd');
  static bool get bundled => File(envdPath).existsSync();

  // Integration bundles can supply an isolated registry and MCP directory
  // without changing discovery or storage in the installed application.
  @visibleForTesting
  Future<List<WslDistribution>> Function()? discoverForTest;
  @visibleForTesting
  Directory? mcpDirectoryForTest;

  late SharedPreferences _prefs;
  CoreConfig? _config;
  late String _key;
  bool? _choice;
  bool get needsConsent => _config != null && bundled && _choice == null;
  bool get enabled => _choice == true;
  String? name;
  String? _token;
  _Envd? _native;
  EnvdState get state => _native?.state ?? EnvdState.off;
  String? get error => _native?.error;
  List<String> get log => _native?.log ?? const [];

  final _guests = <String, _Envd>{};
  List<WslDistribution> distributions = const [];
  String? discoveryError;
  final _errors = <String, String>{};
  Timer? _scan;
  int _epoch = 0;
  Future<void>? _refreshing;
  String _guestKey(String id) => '$_key.wsl.$id';
  Map<String, dynamic> _saved(String id) =>
      jsonDecode(_prefs.getString(_guestKey(id)) ?? '{}') as Map<String, dynamic>;
  bool wslEnabled(String id) => _config != null && _saved(id)['enabled'] != false;
  EnvdState wslState(String id) => _guests[id]?.state ?? EnvdState.off;
  String? wslError(String id) => _errors[id] ?? _guests[id]?.error;

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    if (bundled) {
      _store = McpStore(
        mcpDirectoryForTest ?? Directory(p.join((await getApplicationSupportDirectory()).path, 'mcp')),
      );
    }
  }

  void signedIn(CoreConfig config, {String? accountId}) {
    final key = 'device.this_computer.v2.${localScope(config, accountId: accountId)}';
    if (_config != null) {
      if (_key == key && _config!.token == config.token) return;
      // Invalidate pending pairings and detach children synchronously, even
      // when a new login replaces the old one without an intervening logout.
      unawaited(signedOut());
    }
    _config = config;
    _key = key;
    final saved = jsonDecode(_prefs.getString(_key) ?? '{}') as Map;
    name = saved['env'] as String?;
    _token = saved['token'] as String?;
    _choice = saved['enabled'] as bool?;
    if (enabled && bundled && _token != null && name != null) _launch();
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
    final config = _config;
    if (config == null) return;
    final key = _key;
    final stopping = on ? null : stop();
    final epoch = _epoch;
    bool stale() => _config != config || epoch != _epoch;
    if (stopping != null) await stopping;
    if (on) {
      final api = CoreApi(config);
      final envs = await api.envs();
      if (stale()) return;
      if (_token == null || !envs.any((e) => e.name == name)) {
        final candidate = environmentName(Platform.localHostname, envs.map((e) => e.name).toSet());
        final created = await api.createEnv(name: candidate);
        if (stale()) return;
        name = candidate;
        _token = created.pairingToken;
      }
    }
    if (stale()) return;
    await _prefs.setString(key, jsonEncode({'env': name, 'token': _token, 'enabled': on}));
    if (stale()) return;
    _choice = on;
    if (on) {
      _launch();
    }
    notifyListeners();
  }

  late McpStore _store;

  /// envd reads and saves the settings itself; clients edit them through the server.
  Future<String?> _mcpPath(String token) async {
    try {
      return await _store.prepare(token);
    } catch (_) {
      // A broken local file must not take down shell or the other environments.
      return null;
    }
  }

  void _launch() {
    if (_native == null) {
      final native = _native = _Envd(_config!, name!, _token!, notifyListeners);
      final epoch = _epoch;
      unawaited(
        _mcpPath(_token!).then((path) async {
          if (epoch != _epoch || native != _native) return;
          native.mcp = path;
          await native.start();
        }),
      );
    } else {
      unawaited(_native!.start());
    }
    if (!Platform.isWindows) return;
    _scan?.cancel();
    _scan = Timer.periodic(const Duration(seconds: 45), (_) => unawaited(refreshWsl()));
    unawaited(refreshWsl());
  }

  Future<void> refreshWsl() {
    if (_native == null || !Platform.isWindows) return Future.value();
    return _refreshing ??= _discover(_epoch);
  }

  Future<void> _discover(int epoch) async {
    try {
      final found = await (discoverForTest ?? WslDistribution.discover)();
      if (_epoch != epoch) return;
      distributions = found;
      discoveryError = null;
      for (final id in _guests.keys.toList()) {
        if (!found.any((d) => d.id == id)) await _guests.remove(id)!.stop();
        if (_epoch != epoch) return;
      }
      for (final d in found) {
        if (_epoch != epoch) return;
        if (wslEnabled(d.id) && !_guests.containsKey(d.id)) await _connect(d, epoch);
      }
    } catch (e) {
      if (epoch == _epoch) discoveryError = '$e';
    } finally {
      if (epoch == _epoch) {
        _refreshing = null;
        notifyListeners();
      }
    }
  }

  final _pairing = <String>{};
  Future<void> _connect(WslDistribution d, int epoch) async {
    if (!_pairing.add(d.id)) return;
    final config = _config!;
    final key = _guestKey(d.id);
    final parent = name!;
    try {
      _errors.remove(d.id);
      final saved = _saved(d.id);
      if (saved['token'] == null || saved['parent'] != parent) {
        final api = CoreApi(config);
        final envs = await api.envs();
        if (epoch != _epoch || !wslEnabled(d.id)) return;
        final candidate = environmentName('$parent-wsl-${d.name}', envs.map((e) => e.name).toSet());
        final created = await api.createEnv(name: candidate, wsl: WslOrigin(parent, d.name, d.version));
        if (epoch != _epoch) return;
        final current = jsonDecode(_prefs.getString(key) ?? '{}') as Map;
        await _prefs.setString(
          key,
          jsonEncode({...current, 'env': candidate, 'parent': parent, 'token': created.pairingToken}),
        );
      }
      if (epoch != _epoch || !wslEnabled(d.id) || !distributions.any((item) => item.id == d.id)) return;
      final prefs = _saved(d.id);
      final guest = _Envd(
        config,
        prefs['env'] as String,
        prefs['token'] as String,
        notifyListeners,
        distribution: d,
        mcp: await _mcpPath(prefs['token'] as String),
      );
      if (epoch != _epoch || !wslEnabled(d.id) || _guests.containsKey(d.id)) return;
      _guests[d.id] = guest;
      await guest.start();
    } catch (e) {
      if (epoch == _epoch) _errors[d.id] = '$e';
    } finally {
      if (epoch == _epoch) {
        _pairing.remove(d.id);
        notifyListeners();
      }
    }
  }

  Future<void> setWslEnabled(WslDistribution d, bool on) async {
    if (_native == null || !distributions.any((item) => item.id == d.id)) return;
    final epoch = _epoch;
    await _prefs.setString(_guestKey(d.id), jsonEncode({..._saved(d.id), 'enabled': on}));
    if (epoch != _epoch) return;
    _errors.remove(d.id);
    if (on) {
      if (!_guests.containsKey(d.id)) await _connect(d, epoch);
    } else {
      await _guests.remove(d.id)?.stop();
    }
    notifyListeners();
  }

  Future<void> stop() async {
    _epoch++;
    _refreshing = null;
    _scan?.cancel();
    _scan = null;
    _pairing.clear();
    _errors.clear();
    discoveryError = null;
    distributions = const [];
    final processes = [?_native, ..._guests.values];
    _native = null;
    _guests.clear();
    await Future.wait(processes.map((p) => p.stop()));
    notifyListeners();
  }
}

/// One independent Windows-side connection, including its own retry budget.
class _Envd {
  _Envd(this.config, this.name, this.token, this.changed, {this.distribution, this.mcp});

  /// Settings file envd loads and saves. Null starts envd with empty,
  /// read-only settings instead of envd's shared default file.
  String? mcp;
  final CoreConfig config;
  final String name;
  final String token;
  final VoidCallback changed;
  final WslDistribution? distribution;
  bool active = true;
  EnvdState state = EnvdState.off;
  String? error;
  final List<String> log = [];
  Process? _proc;
  int _generation = 0;
  int _restarts = 0;
  Timer? _retry;

  Future<void>? _starting;
  Future<void> start() {
    if (_proc != null || !active || state == EnvdState.starting) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    final generation = ++_generation;
    state = EnvdState.starting;
    error = null;
    log.clear();
    changed();
    if (generation != _generation) return;
    final base = Uri.parse(CoreConfig.normalize(config.baseUrl));
    final ws = base.replace(scheme: base.scheme == 'https' ? 'wss' : 'ws').toString();
    try {
      final proc = await Process.start(
        ThisComputer.envdPath,
        [
          '--hub-url',
          ws,
          '--name',
          name,
          '--exit-with-stdin',
          '--mcp-config',
          mcp ?? '-',
          if (distribution != null) ...['--wsl', distribution!.id],
        ],
        environment: {'ENVD_TOKEN': token, 'ENVD_MCP_CONFIG': mcp ?? '-'},
      );
      if (generation != _generation) {
        proc.kill();
        await proc.exitCode.timeout(const Duration(seconds: 5), onTimeout: () => -1);
        return;
      }
      _proc = proc;
      if (mcp == null) proc.stdin.writeln('{}');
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
        changed();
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
          if (_restarts < 5) _retry = Timer(Duration(seconds: 2 << _restarts++), start);
          changed();
        }),
      );
    } on ProcessException catch (e) {
      if (generation != _generation) return;
      state = EnvdState.failed;
      error = e.message;
      changed();
    }
  }

  Future<void> stop() async {
    active = false;
    _generation++;
    _retry?.cancel();
    final proc = _proc;
    _proc = null;
    state = EnvdState.off;
    error = null;
    // A process may still be spawning. Its invalidated generation owns
    // the late handle; wait for it before admitting another direct login.
    if (proc == null) {
      await _starting;
    } else {
      unawaited(proc.stdin.close().catchError((_) {}));
      await proc.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          proc.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
    }
    changed();
  }
}
