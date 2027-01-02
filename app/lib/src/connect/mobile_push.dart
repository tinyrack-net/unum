import 'dart:async';
import 'dart:convert';
import 'dart:math' show min;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../core_client.dart';
import '../local_scope.dart';
import '../notifications/preferences.dart';
import 'push_policy.dart';

typedef BrokerBinding = ({String serverId, String sessionId});

enum PushAvailability { checking, available, localUnsupported, disabledByAdmin, unsupported, failed }

enum PushRegistration { inactive, pending, registered, failed, unknown }

/// One owner per authenticated login, retained across Connect handoffs. Native
/// callbacks are hints, never identity, permission or consent.
final class MobilePush extends ChangeNotifier {
  MobilePush({
    required this.preferences,
    required this.accountId,
    required this.currentApi,
    required this.open,
    this.expected,
    this.directSocket = WebSocketChannel.connect,
  });
  final AlertPreferences preferences;
  final String? accountId;
  final BrokerBinding? expected;
  final CoreApi? Function() currentApi;
  final ValueChanged<String> open;
  final WebSocketChannel Function(Uri) directSocket;
  static const _channel = MethodChannel('net.tinyrack.unum/connect_tls');
  static const _consent = 'push-v2';
  static const _timeout = Duration(seconds: 10);
  static int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  static Future<T?> _native<T>(String method, [Map<String, Object> args = const {}]) =>
      _channel.invokeMethod<T>(method, args).timeout(_timeout);

  AppLifecycleListener? _listener;
  bool _disposed = false, _ending = false;
  PushAvailability _availability = PushAvailability.checking;
  PushAvailability get availability => _availability;
  bool get supported => _availability == PushAvailability.available;
  bool get statusFailed => _availability == PushAvailability.failed;
  bool _permissionDenied = false;
  bool get permissionDenied => _permissionDenied;
  bool _reset = false;
  bool get canResetGrant => _reset && !enabled && !_submitting;
  bool _submitting = false;
  bool get canEnable => supported && !_reset && !_submitting && !enabled;
  bool get enabled => _active != null && preferences.enabled;
  bool get submitting => _submitting;
  PushRegistration _registration = PushRegistration.inactive;
  PushRegistration get registration => _registration;
  BrokerBinding? _binding;
  CoreApi? _lastApi, _grant;
  ConnectPushSession? _active;
  CoreApi? get _api => _disposed || _ending ? null : currentApi();
  bool get _foreground => WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  Map<String, String> get _fields => {
    'serverId': _binding!.serverId,
    'accountId': accountId!,
    'sessionId': _binding!.sessionId,
  };
  Map<String, Object> _settings(String device, int expires) => {
    ..._fields,
    'deviceId': device,
    'expiresAt': expires,
    'completed': preferences.completed,
    'failed': preferences.failed,
    'waiting': preferences.waiting,
    'minimumSeconds': preferences.minimumSeconds,
  };

  // Only a scoped non-authenticating reference. Never persist the URL, bearer,
  // provider token or delivery key. Legacy alert preferences are not consent.
  static String _key(CoreConfig config, BrokerBinding? pair) {
    final scope = pair == null
        ? localScope(config)
        : sha256.convert(utf8.encode(jsonEncode([pair.serverId, pair.sessionId]))).toString();
    return 'notifications.$_consent.$scope';
  }

  String get _marker => _key(_lastApi!.config, expected);
  Future<bool> _consented() async =>
      (await SharedPreferences.getInstance()).getString(_marker) == jsonEncode(_fields);

  /// Even if a restored direct login went offline before /me or status, its
  /// exact login scope can still revoke (never activate) the local registration.
  static Future<void> clearStored(CoreConfig config, {String? account, BrokerBinding? pair}) async {
    await _clearStored(config, account, pair);
  }

  static Future<bool> _clearStored(CoreConfig config, String? account, BrokerBinding? pair) async {
    try {
      final key = _key(config, pair);
      final store = await SharedPreferences.getInstance();
      final value = store.getString(key);
      if (value == null) return false;
      final fields = Map<String, String>.from(jsonDecode(value) as Map);
      if (fields.length != 3 ||
          !['serverId', 'accountId', 'sessionId'].every((k) => fields[k]?.isNotEmpty == true) ||
          account != null && fields['accountId'] != account ||
          pair != null && (fields['serverId'] != pair.serverId || fields['sessionId'] != pair.sessionId)) {
        return false;
      }
      final removal = store.remove(key);
      final cleared = await Future.wait([removal, _native<bool>('clearBroker', fields)]);
      return cleared.every((value) => value == true);
    } catch (_) {
      // An unavailable plugin must not keep a session signed in.
      return false;
    }
  }

  Future<void> _tail = Future.value();
  Future<void> _queue(Future<void> Function() fn) => _tail = _tail.then((_) async {
    if (_api == null) return;
    try {
      await fn();
    } catch (_) {
      _registration = PushRegistration.unknown;
      if (!_reset) _availability = PushAvailability.failed;
      _grant = null;
    }
    if (!_disposed && !_ending) notifyListeners();
  });

  Future<void> start() {
    _lastApi = _api;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'pushTapAvailable' && _foreground) await _queue(_consume);
      if (call.method == 'brokerTokenChanged' && supported && enabled && !_reset && !_submitting) {
        final previous = _active;
        await _queue(() async {
          if (previous != _active || !enabled || _reset || !supported) return;
          final api = _api!;
          final status = await api.notificationsStatus();
          if (api != _api ||
              previous == null ||
              status == null ||
              !status.available ||
              status.pending ||
              status.serverId != previous.serverId ||
              status.accountId != previous.accountId ||
              status.sessionId != previous.sessionId ||
              status.deviceId != previous.deviceId ||
              await _native<String>('brokerState', _fields) != previous.deviceId) {
            return;
          }
          await _register(api, previous: previous);
        });
      }
    });
    _listener = AppLifecycleListener(onResume: () => unawaited(refresh()));
    return refresh();
  }

  Future<void> refresh() => _queue(() async {
    final api = _lastApi = _api!;
    if (accountId == null || api.config.connectClient != null && expected == null) {
      _unavailable(PushAvailability.failed);
      return;
    }
    if (api.config.connectClient == null &&
        (api.config.token?.isNotEmpty != true || Uri.tryParse(api.config.baseUrl)?.scheme != 'https')) {
      _unavailable(PushAvailability.localUnsupported);
      return;
    }
    bool local;
    try {
      local = await _native<bool>('brokerAvailable') == true;
    } on MissingPluginException {
      local = false;
    }
    if (api != _api) return;
    if (!local) {
      _unavailable(PushAvailability.localUnsupported);
      return;
    }
    // OS withdrawal must take effect locally even when a status read fails.
    final saved = (await SharedPreferences.getInstance()).getString(_marker);
    if (api != _api) return;
    if (saved != null && await _native<bool>('brokerAuthorized') == false) {
      if (api != _api) return;
      _active = null;
      _permissionDenied = true;
      final cleared = await _clearStored(api.config, accountId, expected);
      if (api != _api) return;
      if (cleared) await api.disableNotifications();
    }
    if (_permissionDenied && saved == null && await _native<bool>('brokerAuthorized') == true) {
      _permissionDenied = false;
    }
    if (api != _api) return;
    BrokerUnavailable? reason;
    final status = await api.notificationsStatus(onUnavailable: (value) => reason = value);
    if (api != _api) return;
    if (status == null) {
      // No authenticated binding: never clear the saved consent or revoke a device.
      _unavailable(switch (reason) {
        BrokerUnavailable.disabledByAdmin => PushAvailability.disabledByAdmin,
        BrokerUnavailable.unsupported => PushAvailability.unsupported,
        null => PushAvailability.failed,
      });
      return;
    }
    if (status.accountId != accountId) {
      _active = null;
      _unavailable(PushAvailability.failed);
      return;
    }
    final binding = (serverId: status.serverId, sessionId: status.sessionId);
    final prior = _binding ?? expected;
    if (prior != null && prior != binding) {
      _active = null;
      _unavailable(PushAvailability.failed);
      // A provider change rotates the server identity, not the direct login.
      // A QR identity or different session must never be rebound this way.
      if (expected != null ||
          prior.sessionId != binding.sessionId ||
          status.deviceId != null ||
          status.pending) {
        return;
      }
      if (await _consented()) await _clear();
      if (api != _api) return;
      _reset = false;
      _registration = PushRegistration.inactive;
    }
    _binding = binding;
    _availability = status.available ? PushAvailability.available : PushAvailability.unsupported;
    if (!status.available) {
      _grant = null;
      _active = null;
      if (await _consented() && api == _api) await _disable(api, remote: status.deviceId != null);
      return;
    }
    await preferences.load();
    final consent = await _consented();
    if (api != _api) return;
    if (status.pending) {
      _active = null;
      _reset = true;
      _registration = PushRegistration.pending;
      return;
    }
    if (!consent) {
      _active = null;
      _reset = status.deviceId != null;
      _registration = _reset ? PushRegistration.unknown : PushRegistration.inactive;
      return;
    }
    final device = status.deviceId;
    final expires = min(status.expiresAt ?? 0, _now() + 86400);
    final authorized = await _native<bool>('brokerAuthorized') == true;
    if (api != _api) return;
    if (!authorized) _permissionDenied = true;
    if (!authorized ||
        !preferences.enabled ||
        device == null ||
        expires <= _now() ||
        await _native<String>('brokerState', _fields) != device) {
      if (api == _api) await _disable(api, remote: device != null);
      return;
    }
    if (api != _api) return;
    _activate(device, expires);
    await _update();
    if (_foreground) await _consume();
  });

  void _unavailable(PushAvailability value) {
    _availability = value;
    _grant = null;
    if (value != PushAvailability.failed) _active = null;
  }

  void _activate(String device, int expires) {
    _active = (
      serverId: _binding!.serverId,
      accountId: accountId!,
      sessionId: _binding!.sessionId,
      deviceId: device,
      expiresAt: expires,
    );
    _permissionDenied = false;
    _registration = PushRegistration.registered;
    _reset = false;
  }

  /// The permission prompt starts from the explicit switch gesture.
  Future<bool> requestPermission() async {
    _grant = null;
    final api = _api;
    if (api == null || !canEnable) return false;
    try {
      final allowed = await _channel.invokeMethod<bool>('requestBrokerPermission', const {});
      if (api != _api || !canEnable) return false;
      _permissionDenied = allowed != true;
      if (!_permissionDenied) {
        _grant = api;
        return true;
      }
    } catch (_) {
      if (api != _api) return false;
      _registration = PushRegistration.failed;
    }
    notifyListeners();
    return false;
  }

  Future<void> setEnabled(bool value) {
    final api = _api;
    final granted = _grant;
    _grant = null;
    if (api == null || _submitting) return Future.value();
    if (!value) {
      if (!enabled && !(supported && canResetGrant)) return Future.value();
      _active = null;
      _reset = true;
      return _queue(() => _disable(_api!, remote: true));
    }
    if (!supported || api != granted) return Future.value();
    return _queue(() async {
      if (api == _api && canEnable) await _register(api);
    });
  }

  Future<void> _register(CoreApi api, {ConnectPushSession? previous}) async {
    bool current() => api == _api && previous == _active;
    if (previous != null && (previous.expiresAt <= _now() || !await _consented())) return;
    if (!current()) return;
    if (await _native<bool>('brokerAuthorized') != true) {
      if (previous != null && current()) await _disable(api, remote: true);
      _permissionDenied = true;
      _registration = PushRegistration.inactive;
      return;
    }
    if (!current()) return;
    _registration = PushRegistration.pending;
    _submitting = true;
    notifyListeners();
    var submitted = false;
    Uint8List? token;
    try {
      final prepared = await _channel
          .invokeMapMethod<String, dynamic>('prepareBroker', {..._fields, 'consent': _consent})
          .timeout(const Duration(seconds: 45));
      // Platform-channel data may be an unmodifiable view. Wipe our own
      // mutable copy without turning a successful PUT into a failed handoff.
      final received = prepared?['token'] as Uint8List?;
      if (received != null && received.length <= 4096) token = Uint8List.fromList(received);
      if (!current()) return;
      if (prepared == null ||
          token == null ||
          prepared['attempt'] is! String ||
          await _native<bool>('brokerAuthorized') != true) {
        throw StateError('Unavailable');
      }
      if (!current()) return;
      submitted = true;
      _reset = true;
      final receipt = await api
          .registerNotifications(
            provider: prepared['provider'] as String,
            token: token,
            publicKey: prepared['publicKey'] as Uint8List,
            previous: previous?.deviceId,
          )
          .whenComplete(() => token!.fillRange(0, token.length, 0));
      if (!current()) return;
      final expires = min(receipt.expiresAt, _now() + 86400);
      final committed = await _native<bool>('commitBroker', {
        ..._settings(receipt.deviceId, expires),
        'attempt': prepared['attempt'] as String,
        'wrappedKey': receipt.wrappedKey,
      });
      if (!current()) return;
      if (committed != true) throw StateError('Not committed');
      final store = await SharedPreferences.getInstance();
      if (!current()) return;
      if (!await store.setString(_marker, jsonEncode(_fields))) throw StateError('Not saved');
      if (!current()) return;
      await preferences.setEnabled(true);
      if (current()) _activate(receipt.deviceId, expires);
    } catch (_) {
      if (!current()) return;
      _registration = submitted ? PushRegistration.unknown : PushRegistration.failed;
      if (submitted) {
        _active = null;
        await _clear();
      }
    } finally {
      _submitting = false;
      token?.fillRange(0, token.length, 0);
    }
  }

  Future<void> update() => _queue(_update);
  Future<void> _update() async {
    final active = _active;
    final api = _api;
    if (api == null || active == null) return;
    if (await _native<bool>('updateBroker', _settings(active.deviceId, active.expiresAt)) != true &&
        api == _api) {
      await _disable(api, remote: true);
      _registration = PushRegistration.failed;
    }
  }

  Future<void> _clear() async {
    try {
      if (await _native<bool>('clearBroker', _fields) != true) throw StateError('Not cleared');
    } finally {
      final store = await SharedPreferences.getInstance();
      if (!await store.remove(_marker)) throw StateError('Not cleared');
    }
  }

  Future<void> _disable(CoreApi api, {required bool remote}) async {
    _active = null;
    _reset = true;
    _grant = null;
    try {
      await _clear();
    } finally {
      if (remote) await api.disableNotifications();
    }
    _registration = PushRegistration.inactive;
    _reset = false;
  }

  Future<void> logout() async {
    _ending = true;
    final api = _lastApi;
    if (api == null) return;
    if (_binding == null || !enabled && !_reset && !_submitting) {
      return clearStored(api.config, account: accountId, pair: expected);
    }
    try {
      await _disable(api, remote: enabled || _reset).timeout(const Duration(seconds: 3));
    } catch (_) {
      // Never block sign-out on a missing plugin or unavailable server.
    }
  }

  ConnectPushSession? get _session => _api == null || !enabled ? null : _active;
  late final _policy = ConnectPushPolicy(
    preferences: preferences,
    hasConsent: () => enabled,
    currentSession: () => _session,
    localDeviceId: () => _active?.deviceId ?? '',
    isForeground: () => _foreground,
    nowSeconds: _now,
    refreshAuthenticated: _snapshot,
  );
  Future<ConnectPushSnapshot?> _snapshot() async {
    final session = _session;
    final api = _api;
    if (session == null || api == null) return null;
    final config = api.config;
    final socket =
        config.connectClient?.openSocket('/api/events?sparse=true') ?? directSocket(config.activityStream());
    try {
      await socket.ready.timeout(_timeout);
      final frame = jsonDecode(await socket.stream.first.timeout(_timeout) as String);
      if (api != _api || frame['type'] != 'snapshot') return null;
      return (
        session: session,
        activities: [for (final item in frame['activities'] as List) ConversationActivity.fromJson(item)],
      );
    } finally {
      await socket.sink.close().timeout(_timeout);
    }
  }

  Future<void> _consume() async {
    final session = _session;
    if (session == null || !_foreground) return;
    final api = _api;
    try {
      final raw = await _native<Object>('consumeBrokerTap', _fields);
      if (raw == null || session != _session || !_foreground || api != _api) return;
      final data = raw is String ? jsonDecode(raw) : raw;
      final event = ConnectPushEvent.fromJson(Map<String, dynamic>.from(data as Map));
      final id = await _policy.consumeTap(event);
      if (id != null && _foreground && session == _session && api == _api) open(id);
    } catch (_) {
      // Invalid, stale or unavailable: consumed without logging or replay.
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _listener?.dispose();
    _channel.setMethodCallHandler(null);
    super.dispose();
  }
}
