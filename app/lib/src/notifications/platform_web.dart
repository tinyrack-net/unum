import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

@JS('window.Notification')
external JSFunction? get _notification;

class SystemAlerts {
  final _active = <String, web.Notification>{};
  bool _disposed = false;

  bool get supported {
    final nav = web.window.navigator;
    // iPadOS can report itself as desktop Safari.
    return !_disposed &&
        defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.iOS &&
        !RegExp('Android|Mobile|iPhone|iPad|iPod', caseSensitive: false).hasMatch(nav.userAgent) &&
        !(nav.platform.startsWith('Mac') && nav.maxTouchPoints > 1) &&
        web.window.isSecureContext &&
        _notification != null;
  }

  bool get focused => web.document.visibilityState == 'visible' && web.document.hasFocus();

  /// Call directly from the opt-in gesture (before any asynchronous work).
  Future<bool> requestPermission() async {
    if (!supported) return false;
    try {
      return switch (web.Notification.permission) {
        'granted' => true,
        'default' => (await web.Notification.requestPermission().toDart).toDart == 'granted',
        _ => false,
      };
    } catch (_) {
      return false;
    }
  }

  Future<void> show({
    required String id,
    required String title,
    required String body,
    required VoidCallback onClick,
  }) async {
    if (!supported || web.Notification.permission != 'granted') return;
    _close(id);
    final alert = web.Notification(title, web.NotificationOptions(body: body, tag: id));
    _active[id] = alert;
    alert.onclick = ((web.Event event) {
      if (_active[id] != alert) return;
      event.preventDefault();
      web.window.focus();
      _close(id);
      onClick();
    }).toJS;
    alert.onclose = alert.onerror = ((web.Event _) {
      if (_active[id] == alert) _active.remove(id);
    }).toJS;
  }

  void _close(String id) {
    final alert = _active.remove(id);
    if (alert == null) return;
    alert.onclick = alert.onclose = alert.onerror = null;
    alert.close();
  }

  Future<void> dismiss(String id) async => _close(id);

  void dispose() {
    _disposed = true;
    for (final id in _active.keys.toList()) {
      _close(id);
    }
  }
}
