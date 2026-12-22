import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum BrowserBackend { disabled, embedded, cdp }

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
  BrowserBackend backend = BrowserBackend.disabled;
  String browser = '';

  bool get browserBundled {
    final root = p.join(p.dirname(executable), 'browser');
    if (Platform.isWindows) {
      return File(p.join(root, 'bootstrap.exe')).existsSync() &&
          File(p.join(root, 'unum_browser.dll')).existsSync();
    }
    if (!Platform.isLinux && !Platform.isMacOS) return false;
    final helper = File(
      Platform.isMacOS
          ? p.join(
              p.dirname(p.dirname(executable)),
              'Helpers',
              'Unum Browser.app',
              'Contents',
              'MacOS',
              'Unum Browser',
            )
          : p.join(root, 'unum-browser'),
    );
    return helper.existsSync() && (helper.statSync().mode & 0x49) != 0; // POSIX execute bits
  }

  static const _key = 'desktop.server.options';

  Future<void> start() async {
    final prefs = await SharedPreferences.getInstance();
    final options = jsonDecode(prefs.getString(_key) ?? '{}') as Map;
    shared = options['shared'] == true;
    browser = options['browser'] as String? ?? '';
    // Older versions stored only the optional CDP URL.
    backend = switch (options['browserBackend']) {
      null => browser.isEmpty ? BrowserBackend.disabled : BrowserBackend.cdp,
      String name => BrowserBackend.values.byName(name),
      _ => throw const FormatException(),
    };
    await _launch(shared, backend, browser);
  }

  static bool validBrowser(String value) {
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

  void _validate(BrowserBackend mode, String cdp) {
    if (mode == BrowserBackend.cdp && !validBrowser(cdp)) throw const FormatException();
    if (mode == BrowserBackend.embedded && !browserBundled) {
      throw StateError('Bundled browser unavailable');
    }
  }

  Future<void> configure(bool share, BrowserBackend mode, String cdp) async {
    _validate(mode, cdp);
    final prefs = await SharedPreferences.getInstance();
    await stop();
    try {
      await _launch(share, mode, cdp);
      if (!await prefs.setString(
        _key,
        jsonEncode({'shared': share, 'browserBackend': mode.name, 'browser': cdp}),
      )) {
        throw const FileSystemException();
      }
      shared = share;
      backend = mode;
      browser = cdp;
    } catch (_) {
      await stop();
      await _launch(shared, backend, browser);
      rethrow;
    }
  }

  Future<void> _launch(bool share, BrowserBackend mode, String cdp) async {
    // A removed component must not strand the local server or switch it to CDP.
    if (mode != BrowserBackend.embedded) _validate(mode, cdp);
    if (running) throw StateError('Invalid local server state');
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
        '--browser-backend',
        mode.name,
        if (mode == BrowserBackend.cdp) ...['--browser-cdp-url', cdp],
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
            'DISPLAY',
            'XAUTHORITY',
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
