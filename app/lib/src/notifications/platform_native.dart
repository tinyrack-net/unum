import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications_windows/flutter_local_notifications_windows.dart';
import 'package:window_manager/window_manager.dart' as wm;

import 'platform_linux.dart';

const _channel = MethodChannel('net.tinyrack.unum/alerts');

// The COM activation factory is registered once per process. Keep a single
// plugin even if the signed-in session (and its callbacks) changes.
final _windows = FlutterLocalNotificationsWindows();
Future<bool>? _registration;
SystemAlerts? _owner;
const _aumid = 'Tinyrack.Unum';

class SystemAlerts {
  final _active = <String, int>{};
  final _callbacks = <int, VoidCallback>{};
  static int _next = Random.secure().nextInt(1 << 30);
  bool _disposed = false;
  Future<void> _pending = Future.value();
  late final _linux = LinuxAlerts(_response);

  bool get supported => !_disposed && (Platform.isLinux || Platform.isMacOS || Platform.isWindows);
  bool get focused => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  void _response(int token, bool clicked) {
    final callback = _callbacks.remove(token);
    if (callback == null) return;
    _active.removeWhere((_, value) => value == token);
    if (!clicked) return;
    try {
      final window = wm.WindowManager.instance.getCurrent();
      if (window != null) {
        if (window.isMinimized) window.restore();
        window.show();
        window.focus();
      }
    } finally {
      callback();
    }
  }

  Future<bool> _ready({bool request = false}) async {
    if (!supported) return false;
    if (Platform.isLinux) return _linux.ready();
    if (Platform.isWindows) {
      _registration ??= _windows.initialize(
        settings: const WindowsInitializationSettings(
          appName: 'Unum',
          appUserModelId: _aumid,
          guid: '4939b18e-048e-4f67-8839-05eb0561a456',
        ),
        onDidReceiveNotificationResponse: (response) {
          final token = int.tryParse(response.payload ?? '');
          if (token != null) _owner?._response(token, true);
        },
      );
      if (!await _registration! || _disposed) return false;
      _owner = this;
      return await _channel.invokeMethod<bool>('allowed', _aumid) ?? false;
    }
    _owner = this;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'click' || call.method == 'closed') {
        _response(call.arguments as int, call.method == 'click');
      }
    });
    return !request || (await _channel.invokeMethod<bool>('requestPermission') ?? false);
  }

  Future<bool> requestPermission() async {
    try {
      if (Platform.isLinux && supported) {
        var available = false;
        await _enqueue(() async {
          available = await _ready();
        });
        return available && !_disposed;
      }
      return await _ready(request: true) && !_disposed;
    } catch (_) {
      return false;
    }
  }

  // Invalidate callbacks synchronously; order OS writes even if a dismiss
  // arrives before Notify returns its server-assigned handle.
  Future<void> _enqueue(Future<void> Function() operation) {
    return _pending = _pending.then((_) => operation()).catchError((Object error) {
      debugPrint('System notification unavailable: ${error.runtimeType}');
    });
  }

  Future<void> show({
    required String id,
    required String title,
    required String body,
    required VoidCallback onClick,
  }) {
    if (!supported) return Future.value();
    unawaited(dismiss(id));
    final token = ++_next;
    _active[id] = token;
    _callbacks[token] = onClick;
    return _enqueue(() async {
      var shown = false;
      try {
        if (!_callbacks.containsKey(token) || !await _ready() || !_callbacks.containsKey(token) || focused) {
          return;
        }
        if (Platform.isLinux) {
          await _linux.show(token, title, body);
        } else if (Platform.isWindows) {
          await _channel.invokeMethod<void>('show', [_aumid, '$token', title, body]);
        } else {
          await _channel.invokeMethod<void>('show', {'token': token, 'title': title, 'body': body});
        }
        shown = true;
      } finally {
        if (!shown) _response(token, false);
      }
    });
  }

  Future<void> dismiss(String id) {
    final token = _active.remove(id);
    if (token == null) return Future.value();
    _callbacks.remove(token);
    return _enqueue(() async {
      if (Platform.isLinux) {
        await _linux.dismiss(token);
      } else if (Platform.isWindows) {
        // Match the native activity group, including unpackaged builds.
        await _channel.invokeMethod<void>('dismiss', [_aumid, '$token']);
      } else {
        await _channel.invokeMethod<void>('dismiss', token);
      }
    });
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final id in _active.keys.toList()) {
      unawaited(dismiss(id));
    }
    if (Platform.isLinux) unawaited(_enqueue(_linux.dispose));
    if (_owner == this) {
      _owner = null;
      if (Platform.isMacOS) _channel.setMethodCallHandler(null);
    }
  }
}
