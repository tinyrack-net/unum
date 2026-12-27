import 'dart:js_interop';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:web/web.dart' as web;

List<NavigatorObserver> overlayHistory() => [_OverlayHistory()];

/// Wait for the synthetic Back to finish before pushing a new page URL.
void afterOverlayPop(NavigatorState navigator, VoidCallback navigate) {
  final history = navigator.widget.observers.whereType<_OverlayHistory>().firstOrNull;
  if (history != null && history._returning) {
    history._pendingNavigation = navigate;
  } else {
    navigate();
  }
}

/// GoRouter owns page URLs. Imperative root routes (editors, sheets, viewers)
/// have no URL and must consume Back before the underlying page changes.
/// Keep just one same-URL entry regardless of nesting. No drafts or route
/// arguments enter browser history. A rejected pop re-arms the entry.
class _OverlayHistory extends NavigatorObserver {
  final _routes = <Route<dynamic>>{};
  _OverlayHistory() {
    if (_installed) return;
    _installed = true;
    web.window.addEventListener('popstate', ((web.Event event) => _listening?._back(event)).toJS, true.toJS);
  }

  // Chromium runs window listeners in registration order, even capturing ones.
  // Register once, before the engine reads its first route: otherwise the
  // router handles the synthetic Back too and rebuilds the page underneath.
  static bool _installed = false;
  static _OverlayHistory? _listening;
  bool _armed = false;
  bool _returning = false;
  String? _url;
  VoidCallback? _pendingNavigation;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route.settings is Page || previousRoute == null) return;
    if (_routes.isEmpty &&
        TRAdaptiveWidthClass.fromWidth(MediaQueryData.fromView(View.of(navigator!.context)).size.width) !=
            TRAdaptiveWidthClass.compact) {
      return;
    }
    _routes.add(route);
    _arm();
  }

  void _arm() {
    if (_armed || _returning || _routes.isEmpty) return;
    final window = web.window;
    _url = window.location.href;
    window.history.pushState(window.history.state, '');
    _armed = true;
    _listening = this;
  }

  void _back(web.Event event) {
    final window = web.window;
    _listening = null;
    _armed = false;
    final returning = _returning;
    _returning = false;
    final navigate = _pendingNavigation;
    _pendingNavigation = null;
    if (window.location.href != _url) return;
    event.stopImmediatePropagation();
    if (returning) {
      _arm();
      navigate?.call();
      return;
    }
    final route = _routes.lastOrNull;
    if (route != null && route.isCurrent) {
      route.navigator!.maybePop().whenComplete(_arm);
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (!_routes.remove(route) || _routes.isNotEmpty || !_armed || _returning) return;
    _returning = true;
    web.window.history.back();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (!_routes.remove(route) || _routes.isNotEmpty || !_armed) return;
    if (identical(_listening, this)) _listening = null;
    _armed = false;
    _returning = false;
  }
}
