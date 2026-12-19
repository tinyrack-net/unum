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
import 'feature.dart';
import 'wsl_discovery.dart';

enum EnvdState { off, starting, running, failed }

/// The pairing and the user's decision are scoped to a server, not a login
/// token. Only explicit consent for this server can enable full access.
class ThisComputer extends ChangeNotifier {
  static String get envdPath =>
      p.join(p.dirname(Platform.resolvedExecutable), Platform.isWindows ? 'envd.exe' : 'envd');
  static bool get bundled => File(envdPath).existsSync();

  late SharedPreferences _prefs;
  CoreConfig? _config;
  String get _key => _config!.local
      ? 'device.this_computer.local'
      : 'device.this_computer.full.${CoreConfig.normalize(_config!.baseUrl)}';
  bool? _choice;
  bool get needsConsent => bundled && _choice == null;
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
  bool wslEnabled(String id) => _saved(id)['enabled'] != false;
  EnvdState wslState(String id) => _guests[id]?.state ?? EnvdState.off;
  String? wslError(String id) => _errors[id] ?? _guests[id]?.error;

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    if (bundled) {
      _store = McpStore(Directory(p.join((await getApplicationSupportDirectory()).path, 'mcp')));
    }
  }

  void signedIn(CoreConfig config) {
    _config = config;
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
        await _prefs.remove('$key.mcp.native');
        if (_config != config) return;
        name = candidate;
        _token = created.pairingToken;
      }
    }
    if (_config != config) return;
    await _prefs.setString(key, jsonEncode({'env': name, 'token': _token, 'enabled': on}));
    if (_config != config) return;
    _choice = on;
    if (on) {
      _launch();
    }
    notifyListeners();
  }

  late McpStore _store;
  final _saving = <String>{};
  _Envd? _target(String? id) => id == null ? _native : _guests[id];
  String? _load(String token, String? id) {
    try {
      // Only the pre-release editor used preferences. Migrate on explicit save.
      return _store.read(token) ?? _prefs.getString("$_key.mcp.${id ?? 'native'}");
    } catch (_) {
      // A broken local file must not take down shell or the other environments.
      return null;
    }
  }

  Map<String, dynamic> localServers(String? id) =>
      Map<String, dynamic>.from(jsonDecode(_target(id)?.mcp ?? '{}')['mcpServers'] ?? {});
  List mcpTools(String? id) => jsonDecode(_target(id)?.mcp ?? '{}')['cachedTools'] ?? [];

  Future<void> saveMcp(String? id, Map<String, dynamic> servers, {String? refresh}) async {
    final epoch = _epoch;
    final current = _target(id);
    if (current == null || !enabled || !current.active || !_saving.add(current.token)) {
      throw StateError('offline or busy');
    }
    final legacy = "$_key.mcp.${id ?? 'native'}";
    try {
      if (servers.length > 64) throw const FormatException();
      final previous = localServers(id);
      final changed = <String, dynamic>{};
      for (final entry in servers.entries) {
        final name = entry.key;
        final spec = entry.value;
        if (name.trim().isEmpty ||
            utf8.encode(name).length > 128 ||
            name.contains(RegExp(r'[\x00-\x1f\x7f]')) ||
            spec is! Map ||
            spec.keys.any(
              (key) => !const {'type', 'command', 'args', 'cwd', 'env', 'url', 'enabled'}.contains(key),
            ) ||
            spec['enabled'] is! bool? ||
            spec['cwd'] is! String? ||
            spec['command'] is! String? ||
            spec['url'] is! String? ||
            spec['type'] is! String? ||
            (spec['args'] ?? []).any((v) => v is! String) ||
            (spec['env'] ?? {}).values.any((v) => v is! String)) {
          throw const FormatException();
        }
        if (entry.value['enabled'] != false &&
            (refresh == name || refresh == null || jsonEncode(previous[name]) != jsonEncode(entry.value))) {
          changed[name] = entry.value;
        }
      }
      final tools = mcpTools(id)
          .where(
            (t) =>
                servers.containsKey(t['server']) &&
                servers[t['server']]['enabled'] != false &&
                !changed.containsKey(t['server']),
          )
          .toList();
      if (changed.isNotEmpty) tools.addAll(await _probe(id, changed));
      if (tools.length > 2048 || utf8.encode(jsonEncode(tools)).length > 4 << 20) {
        throw const FormatException();
      }
      if (_epoch != epoch || !current.active) throw StateError('offline');
      await _store.save(current.token, servers, tools);
      await _prefs.remove(legacy);
      if (_epoch != epoch || !current.active) return;
      await current.stop();
      if (_epoch != epoch || current != _target(id)) return;
      current.mcp = jsonEncode({'mcpServers': servers, 'cachedTools': tools});
      current.active = true;
      await current.start();
    } finally {
      _saving.remove(current.token);
    }
  }

  Future<List> _probe(String? id, Map servers) async {
    final probe = await Process.start(envdPath, [
      '--mcp-probe',
      '--mcp-config',
      '-',
      if (id != null) ...['--wsl', id],
    ]);
    final output = probe.stdout.transform(utf8.decoder).join();
    final errors = probe.stderr.drain<void>();
    try {
      probe.stdin.writeln(jsonEncode({'mcpServers': servers}));
      await probe.stdin.close();
      final code = await probe.exitCode.timeout(const Duration(seconds: 60));
      await errors;
      final tools = jsonDecode(await output);
      if (code != 0 || tools is! List) throw const FormatException();
      return tools;
    } finally {
      probe.kill();
    }
  }

  void _launch() {
    _native ??= _Envd(_config!, name!, _token!, notifyListeners, mcp: _load(_token!, null));
    unawaited(_native!.start());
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
      final found = await WslDistribution.discover();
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
        final created = await api.createEnv(
          name: candidate,
          provider: 'node',
          wsl: WslOrigin(parent, d.name, d.version),
        );
        if (created.pairingToken == null) {
          throw FeatureException(currentMessages.thisTheServerDidNotReturnAPairing);
        }
        if (epoch != _epoch) return;
        await _prefs.remove('$_key.mcp.${d.id}');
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
        mcp: _load(prefs['token'] as String, d.id),
      );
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

  Future<void> start() async {
    if (_proc != null || !active || state == EnvdState.starting) return;
    final generation = ++_generation;
    state = EnvdState.starting;
    error = null;
    log.clear();
    changed();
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
          if (mcp != null) ...['--mcp-config', '-'],
          if (distribution != null) ...['--wsl', distribution!.id],
        ],
        environment: {'ENVD_TOKEN': token, 'ENVD_MCP_CONFIG': mcp == null ? '' : '-'},
      );
      if (generation != _generation) {
        proc.kill();
        return;
      }
      _proc = proc;
      if (mcp != null) proc.stdin.writeln(mcp);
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
    if (proc != null) {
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
