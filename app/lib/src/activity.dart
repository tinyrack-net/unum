import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/widgets.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'core_client.dart';
export 'core_client.dart' show ConversationActivity;
import 'l10n/localization.dart';
import 'notifications/platform.dart';
import 'notifications/preferences.dart';
import 'resource_sync.dart';

/// One metadata-only connection per signed-in client. Unlike the chat socket
/// this must continue listening while a desktop window or browser tab is hidden.
class ActivityStore extends ChangeNotifier {
  ActivityStore({SystemAlerts? systemAlerts}) : alerts = systemAlerts ?? SystemAlerts();
  final SystemAlerts alerts;
  final preferences = AlertPreferences();
  final _items = <String, ConversationActivity>{};
  final _reading = <(String, int)>{};
  final _shown = <String>{};
  ConversationActivity? operator [](String? id) => _items[id];
  Iterable<ConversationActivity> get all => _items.values;
  String? Function(String)? titleFor;
  final resources = ResourceSync();
  final networkChange = ValueNotifier<int>(0);
  StreamSubscription<List<ConnectivityResult>>? _network;
  Timer? _handoff;
  bool _versioned = false;
  VoidCallback? syncList;
  ValueChanged<String>? open;
  CoreApi? _api;
  WebSocketChannel? _socket;
  AppLifecycleListener? _lifecycle;
  Timer? _retry, _sync;
  int _attempt = 0;
  bool _snapshot = false;
  bool get hasSnapshot => _snapshot;

  void connect(CoreApi? api) {
    if (identical(_api, api)) return;
    _api = api;
    _networkEpoch++;
    _retry?.cancel();
    _sync?.cancel();
    _handoff?.cancel();
    unawaited(_network?.cancel());
    _network = null;
    resources.disconnect(reset: true);
    _lifecycle?.dispose();
    _lifecycle = null;
    _close();
    _attempt = 0;
    _items.clear();
    _reading.clear();
    for (final id in _shown.toList()) {
      _dismiss(id);
    }
    if (api == null) return;
    _lifecycle = AppLifecycleListener(onResume: _listen);
    // Transport hints only: a route is not proof of server reachability.
    // Fall back to heartbeat and lifecycle recovery without plugin support.
    unawaited(_watchNetwork(api, _networkEpoch));
    _start(api);
  }

  int _networkEpoch = 0;
  Future<void> _watchNetwork(CoreApi api, int epoch) async {
    final connectivity = Connectivity();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
      // connectivity_plus rethrows failed async onListen outside the stream.
      // Probe NetworkManager first; a missing system bus is normal on WSL.
      try {
        await connectivity.checkConnectivity().timeout(const Duration(seconds: 3));
      } on Exception {
        return;
      }
      if (epoch != _networkEpoch) return;
    }
    final started = Stopwatch()..start();
    _network = connectivity.onConnectivityChanged.listen((routes) {
      if (_api != api) return;

      _handoff?.cancel();
      if (routes.contains(ConnectivityResult.none)) return;
      if (started.elapsedMilliseconds < 300 && _retry == null) return;
      _handoff = Timer(const Duration(milliseconds: 150), () {
        networkChange.value++;
        _listen();
      });
    }, onError: (Object _) {});
  }

  Future<void> _start(CoreApi api) async {
    await preferences.load();
    if (identical(api, _api)) _listen();
  }

  void _close() {
    final socket = _socket;
    _socket = null;
    _snapshot = false;
    _versioned = false;
    _sync?.cancel();
    resources.disconnect();
    if (socket != null) unawaited(socket.sink.close().catchError((Object _) {}));
  }

  Future<void> _listen() async {
    final api = _api;
    if (api == null) return;
    _retry?.cancel();
    _retry = null;
    _close();
    WebSocketChannel? channel;
    try {
      final socket =
          api.config.connectClient?.openSocket('/api/events?sparse=true') ??
          WebSocketChannel.connect(api.config.activityStream());
      _socket = channel = socket;
      await socket.ready.timeout(const Duration(seconds: 10));
      if (socket != _socket) return;
      final uptime = Stopwatch()..start();
      await for (final data in socket.stream.timeout(const Duration(seconds: 55))) {
        if (socket != _socket) return;
        final event = jsonDecode(data as String) as Map<String, dynamic>;
        accept(event);
        if (uptime.elapsed.inSeconds >= 20 && _snapshot && (!_versioned || resources.caughtUp)) _attempt = 0;
      }
    } catch (_) {
      // Lost connections, old servers and invalid frames recover via a snapshot.
    } finally {
      if (_api == api && channel == _socket) {
        _close();
        _retry = Timer(retryDelay(_attempt), _listen);
        _attempt++;
      }
    }
  }

  void _refresh() {
    _sync?.cancel();
    _sync = Timer(const Duration(milliseconds: 250), () => syncList?.call());
  }

  @visibleForTesting
  void accept(Map<String, dynamic> frame) {
    final wire = frame['resources'];
    if (wire is Map<String, dynamic> && (_snapshot || frame['type'] == 'snapshot')) {
      _versioned = true;
      resources.observe(
        ResourceVersionWire.decode(wire),
        fileConversation: ResourceVersionWire.fileConversation(wire),
      );
    }
    switch (frame['type']) {
      case 'snapshot':
        final items = [for (final raw in frame['activities'] as List) ConversationActivity.fromJson(raw)];
        seed(items);
        for (final id in _shown.toList()) {
          _dismiss(id);
        }
        if (!_versioned && syncList != null) _refresh();
      case 'progress':
        final a = _items[frame['id']];
        if (!_snapshot || a == null || a.state != 'running' || a.turnId != frame['turn_id']) return;
        final phase = TurnPhase.values.where((p) => p.name == frame['phase']).firstOrNull;
        if (phase == null || a.phase == phase) return;
        _items[a.id] = a.withPhase(phase);
        notifyListeners();
      case 'removed':
        final id = frame['id'] as String;
        _items.remove(id);
        _dismiss(id);
        if (!_versioned && syncList != null) _refresh();
        notifyListeners();
      case 'changed':
        if (!_snapshot) return;
        final a = ConversationActivity.fromJson(frame['activity']);
        final previous = _items[a.id];
        if (previous != null && a.revision <= previous.revision) return;
        _store(a);
        if (!_versioned &&
            syncList != null &&
            (titleFor?.call(a.id) == null || (a.state == 'running' && previous?.turnId != a.turnId))) {
          _refresh();
        }
        if (a.state != 'waiting' && (!a.unread || previous?.state == 'waiting') || a.state == 'running') {
          _dismiss(a.id);
        }
        notifyListeners();
        if (previous != null) _alert(a, frame['notify'] as String?, frame['elapsed_ms'] as int?);
    }
  }

  void _store(ConversationActivity a) {
    if (a.state == 'idle' && !a.unread) {
      _items.remove(a.id);
    } else {
      _items[a.id] = a;
    }
  }

  void seed(List<ConversationActivity> items) {
    _snapshot = true;
    _items
      ..clear()
      ..addEntries(items.map((i) => MapEntry(i.id, i)));
    notifyListeners();
  }

  void _dismiss(String id) {
    if (_shown.remove(id)) unawaited(alerts.dismiss(id));
  }

  void _alert(ConversationActivity a, String? event, int? elapsed) {
    if (event == null || !alerts.supported || alerts.focused || !preferences.enabled) return;
    final body = switch (event) {
      'completed'
          when a.unread && preferences.completed && (elapsed ?? 0) >= preferences.minimumSeconds * 1000 =>
        currentMessages.alertCompletedBody,
      'failed' when a.unread && preferences.failed => currentMessages.alertFailedBody,
      'waiting' when a.state == 'waiting' && preferences.waiting => currentMessages.alertWaitingBody,
      _ => null,
    };
    if (body == null) return;
    final title = preferences.showTitle ? titleFor?.call(a.id) : null;
    _shown.add(a.id);
    unawaited(
      alerts
          .show(
            id: a.id,
            title: title ?? 'Unum',
            body: body,
            onClick: () {
              if (_shown.remove(a.id)) open?.call(a.id);
            },
          )
          .catchError((Object _) {}),
    );
  }

  Future<void> markRead(String id, int seq) async {
    final a = _items[id];
    if (a == null || !a.unread || seq != a.resultSeq || !_reading.add((id, seq))) return;
    final api = _api;
    try {
      if (api == null) {
        _items[id] = ConversationActivity(id: id, resultSeq: seq, readSeq: seq, outcome: a.outcome);
        notifyListeners();
      } else {
        await api.markConversationRead(id, seq).timeout(const Duration(seconds: 10));
      }
    } catch (_) {
      // Never infer success locally. A fresh snapshot retries visibility.
      if (_api == api && _socket != null) _closeAndRetry();
    } finally {
      if (_api == api) _reading.remove((id, seq));
    }
  }

  void _closeAndRetry() {
    _close();
    _retry = Timer(const Duration(seconds: 5), _listen);
  }

  @override
  void dispose() {
    connect(null);
    _sync?.cancel();
    resources.disconnect(reset: true);
    resources.changes.dispose();
    resources.reconnected.dispose();
    networkChange.dispose();
    preferences.dispose();
    alerts.dispose();
    super.dispose();
  }
}
