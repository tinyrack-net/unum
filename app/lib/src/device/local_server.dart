import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Only instantiated by the native desktop app. The child's stdout,
/// not a request to a possibly occupied port, proves that it bound the socket.
class LocalServer {
  LocalServer({String? executable, this.directory, this.port = 7117})
    : executable =
          executable ??
          p.join(
            p.dirname(Platform.resolvedExecutable),
            Platform.isWindows ? 'unum-server.exe' : 'unum-server',
          );
  final String executable;
  final Directory? directory;
  final int port;
  String get url => 'http://127.0.0.1:$port';
  bool get bundled => File(executable).existsSync();
  bool get running => _process != null;
  Process? _process;
  String? setupCode;
  void Function()? onUnexpectedExit;
  bool shared = false;
  String browser = '';
  static const _key = 'desktop.server.options';

  Future<void> start() async {
    final prefs = await SharedPreferences.getInstance();
    final options = jsonDecode(prefs.getString(_key) ?? '{}') as Map;
    shared = options['shared'] == true;
    browser = options['browser'] as String? ?? '';
    await _launch(shared, browser);
  }

  static bool validBrowser(String value) {
    if (value.isEmpty) return true;
    final u = Uri.tryParse(value);
    return u != null &&
        u.scheme == 'http' &&
        u.host.isNotEmpty &&
        u.hasPort &&
        u.port > 0 &&
        u.port <= 65535 &&
        u.userInfo.isEmpty &&
        !u.hasQuery &&
        !u.hasFragment &&
        (u.path.isEmpty || u.path == '/');
  }

  Future<void> configure(bool share, String cdp) async {
    if (!validBrowser(cdp)) throw const FormatException();
    final prefs = await SharedPreferences.getInstance();
    await stop();
    try {
      await _launch(share, cdp);
      if (!await prefs.setString(_key, jsonEncode({'shared': share, 'browser': cdp}))) {
        throw const FileSystemException();
      }
      shared = share;
      browser = cdp;
    } catch (_) {
      await stop();
      await _launch(shared, browser);
      rethrow;
    }
  }

  Future<void> _launch(bool share, String cdp) async {
    if (running || !validBrowser(cdp)) throw StateError('Invalid local server state');
    final data = directory ?? Directory(p.join((await getApplicationSupportDirectory()).path, 'server'));
    await data.create(recursive: true);
    final proc = await Process.start(
      executable,
      [
        '--desktop',
        '--listen',
        '${share ? "0.0.0.0" : "127.0.0.1"}:$port',
        '--data-dir',
        data.path,
        '--web-dir',
        Platform.isMacOS
            ? p.join(p.dirname(p.dirname(executable)), 'Resources', 'web')
            : p.join(p.dirname(executable), 'web'),
        if (cdp.isNotEmpty) ...['--browser-cdp-url', cdp],
      ],
      workingDirectory: data.path,
      includeParentEnvironment: false,
      environment: {
        for (final entry in Platform.environment.entries)
          if (const {
            'SYSTEMROOT',
            'WINDIR',
            'TEMP',
            'TMP',
            'TMPDIR',
            'HOME',
            'PATH',
            'LANG',
            'USERPROFILE',
            'APPDATA',
            'LOCALAPPDATA',
            'TZ',
            'SSL_CERT_FILE',
            'SSL_CERT_DIR',
          }.contains(entry.key.toUpperCase()))
            entry.key: entry.value,
      },
    );
    _process = proc;
    final ready = Completer<String>();
    proc.stderr.drain<void>();
    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (line.startsWith('UNUM_READY ') && !ready.isCompleted) ready.complete(line.substring(11));
          },
          onDone: () {
            if (!ready.isCompleted) ready.completeError(StateError('Server did not start'));
          },
          onError: (Object e) {
            if (!ready.isCompleted) ready.completeError(e);
          },
        );
    try {
      final code = await ready.future.timeout(const Duration(seconds: 10));
      setupCode = code == '-' ? null : code;
    } catch (_) {
      await stop();
      rethrow;
    }
    unawaited(
      proc.exitCode.then((_) {
        if (_process != proc) return;
        _process = null;
        setupCode = null;
        onUnexpectedExit?.call();
      }),
    );
  }

  Future<void> stop() async {
    final proc = _process;
    _process = null;
    setupCode = null;
    if (proc == null) return;
    try {
      await proc.stdin.close();
    } on IOException {
      proc.kill();
    }
    try {
      await proc.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
      await proc.exitCode;
    }
  }
}
