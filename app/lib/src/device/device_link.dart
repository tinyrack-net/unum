import 'package:unum_app/src/l10n/localization.dart';

import '../connection_monitor.dart';

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../core_client.dart';
import '../local_scope.dart';
import 'capture.dart';
import 'feature.dart';
import 'local_server.dart';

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
  String? _scope;
  SharedPreferences? _prefs;
  WebSocketChannel? _channel;
  bool online = false;
  String _version = '';
  String? _updateState;
  String? _host;
  void reportHost(String? name) {
    if (_closed || name == _host) return;
    _host = name;
    if (online) _channel?.sink.add(jsonEncode(DeviceUpdateWire.updateHost(name)));
  }

  VoidCallback? onRequestUpdate;
  CaptureFeature? get _capture => features.whereType<CaptureFeature>().firstOrNull;
  bool get busy => _running.isNotEmpty || (_capture?.busy ?? false);
  int _sessionEpoch = 0;
  int get sessionEpoch => _sessionEpoch;
  void reportUpdate(String state) {
    if (_closed || _updateState == state) return;
    _updateState = state;
    if (online) _channel?.sink.add(jsonEncode(DeviceUpdateWire.updateState(state)));
  }

  VoidCallback? onOffline;
  ConnectionMonitor? _monitor;
  bool _closed = false;

  /// Calls being answered, so a cancel can be ignored when it comes late.
  final Set<String> _running = {};

  String _key(PlatformFeature f) =>
      f.tool == null ? 'device.feature.${f.id}' : 'device.grant.$_scope.${f.id}';

  // Only the locally launched child qualifies. A loopback URL alone is not ownership.
  LocalServer? _localServer;
  bool get _hosting =>
      _localServer?.running == true && _localServer?.url == _config?.baseUrl && _config?.local == true;
  Iterable<PlatformFeature> get settingsFeatures => features.where((f) => f is! CaptureFeature || !_hosting);

  bool enabled(PlatformFeature f) => f is CaptureFeature && _hosting
      ? supported(f) && _config?.token != null && _localServer!.backend == BrowserBackend.disabled
      : _enabled[f.id] ?? false;

  bool supported(PlatformFeature f) => _supported[f.id] ?? false;

  /// Loads the stored choices, checks support and applies them.
  Future<void> init() async {
    try {
      _version = (await PackageInfo.fromPlatform()).version;
    } catch (_) {
      // Missing platform metadata must not block sign-in.
    }
    final prefs = _prefs = await SharedPreferences.getInstance();
    for (final f in features) {
      bool ok;
      try {
        ok = await f.isSupported();
      } catch (_) {
        ok = false;
      }
      _supported[f.id] = ok;
      // Capture consent belongs to the current login, never preferences.
      if (f is CaptureFeature || f.tool != null) continue;
      try {
        final on = ok && await f.initialEnabled(prefs.getBool(_key(f)) ?? f.defaultEnabled);
        await f.apply(on);
        _enabled[f.id] = on;
      } catch (e) {
        debugPrint('feature ${f.id}: $e');
      }
    }
    final capture = _capture;
    if (capture != null && !supported(capture)) features.remove(capture);
    notifyListeners();
  }

  Future<void> refreshSystemSetting(PlatformFeature feature) async {
    if (feature.tool != null || !supported(feature)) return;
    try {
      final on = await feature.initialEnabled(enabled(feature));
      if (!_closed && enabled(feature) != on) {
        _enabled[feature.id] = on;
        notifyListeners();
      }
    } catch (e) {
      debugPrint('feature ${feature.id}: $e');
    }
  }

  /// Turns a feature on or off. Throws [FeatureException] with a message for
  /// the user when the OS refused.
  Future<void> set(PlatformFeature f, bool on) async {
    if (f is CaptureFeature) {
      if (_hosting ||
          _closed ||
          f != _capture ||
          !supported(f) ||
          _config?.token == null ||
          enabled(f) == on) {
        return;
      }
      _enabled[f.id] = on;
      if (!on) f.cancel(report: online);
      if (online) _channel?.sink.add(jsonEncode(DeviceCaptureWire.available(on)));
      notifyListeners();
      return;
    }
    final grant = f.tool != null;
    if (_closed || (grant && (_scope == null || !supported(f)))) return;
    final epoch = _sessionEpoch;
    final key = _key(f);
    bool stale() => _closed || (grant && epoch != _sessionEpoch);
    final took = await f.setEnabled(on);
    // An OS permission dialog may have outlived the login that opened it.
    if (stale()) return;
    await _prefs!.setBool(key, took);
    if (stale()) return;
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
  void connectTo(CoreConfig? config, {LocalServer? host, String? accountId}) {
    if (_closed) return;
    final scope = config?.token == null ? null : localScope(config!, accountId: accountId);
    if (scope == _scope &&
        config?.baseUrl == _config?.baseUrl &&
        config?.token == _config?.token &&
        config?.local == _config?.local &&
        identical(_localServer, host)) {
      return;
    }
    _sessionEpoch++;
    _disconnect();
    _config = config;
    _localServer = host;
    _scope = scope;
    if (scope != null) {
      // Restore only explicit grants, before the first hello. Never consult
      // device-wide feature preferences for tools such as location.
      for (final f in features) {
        if (f.tool != null && supported(f)) _enabled[f.id] = _prefs?.getBool(_key(f)) == true;
      }
      _monitor = ConnectionMonitor(
        keepAliveWhenHidden: !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS),
        reconnect: _connect,
        ping: () => _channel?.sink.add(jsonEncode({'type': 'ping'})),
        changed: () {
          if (_monitor?.offline == true) onOffline?.call();
          final next = _monitor?.online ?? false;
          if (!next) _capture?.cancel();
          if (online != next) {
            online = next;
            notifyListeners();
          }
        },
      );
      _monitor!.start();
    }
  }

  void _disconnect() {
    _localServer = null;
    _scope = null;
    _host = null;
    _running.clear();
    for (final f in features) {
      if (f.tool != null) _enabled.remove(f.id);
    }
    final capture = _capture;
    if (capture != null) {
      capture.cancel();
      _enabled.remove(capture.id);
    }
    _monitor?.dispose();
    _monitor = null;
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
    _channel?.sink.close();
    _running.clear();
    final channel = WebSocketChannel.connect(config.ws('/devices/ws'));
    _channel = channel;
    try {
      await channel.ready;
    } catch (_) {
      _scheduleRetry(channel);
      return;
    }
    if (_channel != channel) return;
    channel.sink.add(
      jsonEncode({
        'type': 'hello',
        'platform': platform,
        'app_version': _version,
        'update_state': ?_updateState,
        'tools': _tools(),
      }),
    );
    final capture = _capture;
    channel.sink.add(jsonEncode(DeviceCaptureWire.available(capture != null && enabled(capture))));
    _monitor?.connected();
    if (_host != null) channel.sink.add(jsonEncode(DeviceUpdateWire.updateHost(_host)));
    channel.stream.listen(
      (data) {
        if (_channel != channel || !online) return;
        _monitor?.received();
        _onMessage(channel, jsonDecode(data as String) as Map<String, dynamic>);
      },
      onDone: () => _scheduleRetry(channel),
      onError: (_) => _scheduleRetry(channel),
    );
  }

  void _scheduleRetry(WebSocketChannel channel) {
    if (_channel != channel || _closed) return;
    _channel = null;
    _capture?.cancel();
    _monitor?.lost();
  }

  void _announce() => _channel?.sink.add(jsonEncode({'type': 'tools', 'tools': _tools()}));

  Future<void> _onMessage(WebSocketChannel channel, Map<String, dynamic> msg) async {
    switch (msg['type']) {
      case DeviceCaptureWire.start:
        final id = msg['id'];
        if (id is! String) return;
        final capture = _capture;
        if (capture == null || !enabled(capture)) {
          channel.sink.add(jsonEncode(DeviceCaptureWire.result(id)));
          return;
        }
        await capture.start(msg, (frame) {
          if (_channel == channel && online) channel.sink.add(jsonEncode(frame));
        });
      case DeviceCaptureWire.reply:
        if (msg case {'id': final String id, 'reply': final String reply}) _capture?.reply(id, reply);
      case DeviceUpdateWire.requestUpdate:
        if (_updateState != null) onRequestUpdate?.call();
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
        if (_channel == channel && _running.remove(id)) {
          channel.sink.add(jsonEncode({'type': 'result', 'id': id, 'ok': ok, 'output': output}));
        }
      case 'cancel':
        if (msg['id'] case final String id) _capture?.cancel(id: id);
        _running.remove(msg['id']);
    }
  }

  @override
  void dispose() {
    _sessionEpoch++;
    _closed = true;
    _disconnect();
    super.dispose();
  }
}
