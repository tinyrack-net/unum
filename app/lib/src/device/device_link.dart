import 'package:agent_app/src/l10n/localization.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../core_client.dart';
import 'feature.dart';

/// This app's features and its device connection to the server.
///
/// Stores each feature's on/off choice, applies them at startup, and keeps
/// one WebSocket on `/devices/ws` offering the capabilities that are on.
/// The connection reconnects by itself and announces changes at once.
class DeviceLink extends ChangeNotifier {
  DeviceLink(this.features);

  final List<PlatformFeature> features;

  final Map<String, bool> _enabled = {};
  final Map<String, bool> _supported = {};
  CoreConfig? _config;
  WebSocketChannel? _channel;
  bool online = false;
  Timer? _retry;
  int _attempt = 0;
  bool _closed = false;

  /// Calls being answered, so a cancel can be ignored when it comes late.
  final Set<String> _running = {};

  static String _key(String id) => 'device.feature.$id';

  bool enabled(PlatformFeature f) => _enabled[f.id] ?? false;

  bool supported(PlatformFeature f) => _supported[f.id] ?? false;

  /// Loads the stored choices, checks support and applies them.
  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    for (final f in features) {
      bool ok;
      try {
        ok = await f.isSupported();
      } catch (_) {
        ok = false;
      }
      _supported[f.id] = ok;
      final on = ok && (prefs.getBool(_key(f.id)) ?? f.defaultEnabled);
      _enabled[f.id] = on;
      try {
        await f.apply(on);
      } catch (e) {
        debugPrint('feature ${f.id}: $e');
      }
    }
    notifyListeners();
  }

  /// Turns a feature on or off. Throws [FeatureException] with a message for
  /// the user when the OS refused.
  Future<void> set(PlatformFeature f, bool on) async {
    final took = await f.setEnabled(on);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_key(f.id), took);
    _enabled[f.id] = took;
    notifyListeners();
    _announce();
    if (on && !took) {
      throw FeatureException(currentMessages.devicePermissionDenied(f.title.toString()));
    }
  }

  List<Map<String, Object?>> _tools() => [
    for (final f in features)
      if (f.tool != null && enabled(f))
        {'name': f.id, 'description': f.tool!.description, 'parameters': f.tool!.parameters},
  ];

  static String get platform {
    if (kIsWeb) return 'web';
    return Platform.operatingSystem;
  }

  /// Connects (or reconnects) for a signed-in server; null disconnects.
  void connectTo(CoreConfig? config) {
    if (config?.baseUrl == _config?.baseUrl && config?.token == _config?.token) return;
    _config = config;
    _disconnect();
    if (config?.token != null) _connect();
  }

  void _disconnect() {
    _retry?.cancel();
    _channel?.sink.close();
    _channel = null;
    if (online) {
      online = false;
      notifyListeners();
    }
  }

  Future<void> _connect() async {
    final config = _config;
    if (config == null || _closed) return;
    final channel = WebSocketChannel.connect(config.ws('/devices/ws'));
    _channel = channel;
    try {
      await channel.ready;
    } catch (_) {
      _scheduleRetry(channel);
      return;
    }
    if (_channel != channel) return;
    _attempt = 0;
    channel.sink.add(
      jsonEncode({'type': 'hello', 'platform': platform, 'app_version': '1', 'tools': _tools()}),
    );
    online = true;
    notifyListeners();
    channel.stream.listen(
      (data) => _onMessage(channel, jsonDecode(data as String) as Map<String, dynamic>),
      onDone: () => _scheduleRetry(channel),
      onError: (_) => _scheduleRetry(channel),
    );
  }

  void _scheduleRetry(WebSocketChannel channel) {
    if (_channel != channel || _closed) return;
    _channel = null;
    online = false;
    notifyListeners();
    final delay = Duration(milliseconds: 500 * (1 << _attempt.clamp(0, 5)));
    _attempt++;
    _retry = Timer(delay, _connect);
  }

  void _announce() => _channel?.sink.add(jsonEncode({'type': 'tools', 'tools': _tools()}));

  Future<void> _onMessage(WebSocketChannel channel, Map<String, dynamic> msg) async {
    switch (msg['type']) {
      case 'call':
        final id = msg['id'] as String;
        final name = msg['tool'] as String;
        final f = features.where((f) => f.id == name && enabled(f) && f.tool != null).firstOrNull;
        _running.add(id);
        String output;
        bool ok;
        if (f == null) {
          ok = false;
          output = '$name is turned off on this device';
        } else {
          try {
            output = await f.call((msg['arguments'] as Map?)?.cast<String, Object?>() ?? const {});
            ok = true;
          } catch (e) {
            ok = false;
            output = '$e';
          }
        }
        if (_running.remove(id) && _channel == channel) {
          channel.sink.add(jsonEncode({'type': 'result', 'id': id, 'ok': ok, 'output': output}));
        }
      case 'cancel':
        _running.remove(msg['id']);
    }
  }

  @override
  void dispose() {
    _closed = true;
    _disconnect();
    super.dispose();
  }
}
