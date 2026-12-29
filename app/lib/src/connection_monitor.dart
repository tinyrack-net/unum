import 'dart:async';

import 'package:flutter/widgets.dart';

/// Owns retry, liveness and foreground recovery for one socket. Transport
/// availability changes immediately, but a transient outage is not reported
/// as offline until the grace period expires.
class ConnectionMonitor {
  ConnectionMonitor({
    this.keepAliveWhenHidden = false,
    this.idle = const Duration(seconds: 20),
    required this.reconnect,
    required this.ping,
    required this.changed,
  }) {
    _lifecycle = AppLifecycleListener(onStateChange: _state);
  }
  final bool keepAliveWhenHidden;
  final Duration idle;
  final VoidCallback reconnect, ping, changed;
  late final AppLifecycleListener _lifecycle;
  Timer? _retry, _heartbeat, _deadline, _grace;
  int _attempt = 0;
  bool online = false, offline = false;
  bool _background = false, _disposed = false;

  void _state(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || (!keepAliveWhenHidden && state == AppLifecycleState.hidden)) {
      _background = true;
      _cancel();
    } else if (state == AppLifecycleState.resumed && _background) {
      _background = false;
      start();
    }
  }

  void start() {
    if (_disposed || _background) return;
    _retry?.cancel();
    _retry = null;
    _heartbeat?.cancel();
    online = false;
    // A pending handshake alone is not evidence of an outage. Only lost()
    // starts the grace period; retries must not reset it.
    changed();
    _deadline?.cancel();
    _deadline = Timer(const Duration(seconds: 15), lost);
    reconnect();
  }

  void _wait() {
    _grace ??= Timer(const Duration(seconds: 5), () {
      offline = true;
      changed();
    });
  }

  void connected() {
    if (_disposed) return;
    _cancel();
    online = true;
    offline = false;
    received();
    changed();
  }

  void received() {
    if (_disposed || !online || _background) return;
    _attempt = 0;
    _deadline?.cancel();
    _heartbeat?.cancel();
    _heartbeat = Timer(idle, () {
      _deadline = Timer(const Duration(seconds: 15), lost);
      try {
        ping();
      } catch (_) {
        lost();
      }
    });
  }

  void lost() {
    if (_disposed || _retry != null) return;
    online = false;
    _deadline?.cancel();
    _heartbeat?.cancel();
    if (!_background) {
      _wait();
      _retry = Timer(Duration(milliseconds: 500 * (1 << _attempt.clamp(0, 5))), start);
      _attempt++;
    }
    changed();
  }

  void _cancel() {
    _retry?.cancel();
    _retry = null;
    _grace?.cancel();
    _grace = null;
    _heartbeat?.cancel();
    _deadline?.cancel();
  }

  void dispose() {
    _disposed = true;
    _cancel();
    _lifecycle.dispose();
  }
}
