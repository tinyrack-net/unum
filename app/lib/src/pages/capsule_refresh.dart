import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core_client.dart';
import '../resource_sync.dart' show retryDelay;

/// Client-only details. Never extend the server wire enum or expose a run ID.
class PageRefreshStatus extends RefreshStatus {
  const PageRefreshStatus(super.state, {super.message, super.generation, this.error, this.signIn});
  final String? error;
  final Map<String, Object>? signIn;
}

/// Follows one capsule revision's server-side refresh for an open view.
///
/// The server owns single flight and the minimum interval. Detaching stops
/// reading the status but never cancels the run.
class CapsuleRefresh extends ChangeNotifier with WidgetsBindingObserver {
  CapsuleRefresh({
    required this.api,
    required this.id,
    required this.revision,
    this.reconnected,
    this.onSignIn,
    this.permitted = true,
  }) {
    WidgetsBinding.instance.addObserver(this);
    reconnected?.addListener(_wake);
  }
  final CoreApi api;
  final bool permitted;
  final String id;
  final int revision;
  final Listenable? reconnected;

  final Future<String?> Function(RefreshStatus challenge)? onSignIn;
  RefreshStatus? status;
  bool _signingIn = false;

  Future<Map<String, Object>> signInFromPage() async {
    final challenge = status;
    final open = onSignIn;
    if (_signingIn || busy) return {'ok': false, 'error': 'busy'};
    if (!_visible ||
        offline ||
        changed ||
        denied ||
        open == null ||
        challenge == null ||
        challenge.state != RefreshState.loginRequired ||
        challenge != pageStatus.value) {
      return {'ok': false, 'error': 'unavailable'};
    }
    _signingIn = true;
    String? error;
    try {
      error = await open(challenge);
    } on Exception {
      error = 'unavailable';
    } finally {
      _signingIn = false;
    }
    if (_disposed || status != challenge) return {'ok': false, 'error': 'stale'};
    if (error == null) {
      // An approved sign-in may be followed immediately by a page request.
      _cooldown?.cancel();
      _cooldown = null;
    }
    final result = <String, Object>{'ok': error == null, 'error': ?error};
    // The native surface is removed for host confirmation. Its successor
    // receives this outcome instead of replaying the challenge on mount.
    pageStatus.value = PageRefreshStatus(RefreshState.idle, signIn: result);
    return result;
  }

  /// The permission was turned off. Trying again cannot help.
  bool denied = false;

  /// The capsule changed: this view cannot refresh again.
  bool changed = false;

  /// The answer is unknown until the server can be reached again.
  bool offline = false;

  /// State changes for the page. Repeated reads of one state do not notify.
  final pageStatus = ValueNotifier<RefreshStatus?>(null);

  static const _steps = [1, 1, 2, 2, 3, 5];
  static const _pagePause = Duration(seconds: 10);

  Timer? _timer, _cooldown;
  Future<void>? _sending;
  int _request = 0, _polls = 0, _failures = 0;
  bool _attached = false, _opened = false, _disposed = false, _polling = false;

  bool get busy => _sending != null || (status?.running ?? false);

  bool get _visible {
    final state = WidgetsBinding.instance.lifecycleState;
    // An unfocused desktop window is inactive but still on screen.
    return _attached &&
        !_disposed &&
        (state == null || state == AppLifecycleState.resumed || state == AppLifecycleState.inactive);
  }

  void attach() {
    if (_attached) return;
    _attached = true;
    _wake();
  }

  void detach() {
    _attached = false;
    _timer?.cancel();
  }

  /// The saved view is on screen. Only the first call of an opening counts.
  void opened() {
    if (_opened || _disposed) return;
    _opened = true;
    if (!permitted) {
      denied = true;
      _end();
      return;
    }
    // The page may already have asked while its scripts were loading.
    if (!busy && _request == 0) unawaited(_send(force: false));
  }

  /// A person asked for new data.
  Future<void> force() async {
    if (!permitted || _disposed || changed) return;
    // The unforced request may answer that the last result is recent enough.
    await _sending;
    if (_disposed || busy || changed || denied || offline || _signingIn) return;
    await _send(force: true);
  }

  /// The page asked. A script must not run the owner's sign-in in a loop.
  Future<RefreshStatus> forceFromPage() async {
    await _sending;
    if (_disposed) return const RefreshStatus(RefreshState.idle);
    if (!permitted) return const PageRefreshStatus(RefreshState.failed, error: 'denied');
    if (_cooldown == null && !busy && !changed && !denied && !offline && !_signingIn) {
      _cooldown = Timer(_pagePause, () => _cooldown = null);
      await force();
    }
    return pageStatus.value ?? status ?? const RefreshStatus(RefreshState.idle);
  }

  Future<void> _send({required bool force}) => _sending = _post(force: force).whenComplete(() {
    _sending = null;
    if (!_disposed) notifyListeners();
  });

  Future<void> _post({required bool force}) async {
    _timer?.cancel();
    _polls = 0;
    if (force) _failures = 0;
    final request = ++_request;
    denied = false;
    // Let callers register the pending request before announcing it.
    await Future<void>.value();
    if (_disposed) return;
    notifyListeners();
    await _read(request, () => api.refreshCapsule(id, revision: revision, force: force));
  }

  Future<void> _poll() async {
    if (!_visible || _sending != null || _polling) return;
    final request = ++_request;
    _polling = true;
    await _read(request, () => api.capsuleRefreshStatus(id, revision));
    _polling = false;
    // Hidden or reconnected while that read was pending.
    if (!(_timer?.isActive ?? false)) _wake();
  }

  Future<void> _read(int request, Future<RefreshStatus> Function() call) async {
    bool current() => !_disposed && request == _request;
    try {
      final next = await call();
      if (!current()) return;
      offline = false;
      _failures = 0;
      _apply(next);
      if (next.running) {
        _schedule(Duration(seconds: _steps[_polls]));
        if (_polls < _steps.length - 1) _polls++;
      }
    } on ApiException catch (e) {
      if (!current()) return;
      if (e.connectionFailure && !e.unauthorized) {
        offline = true;
        // A lost POST response is ambiguous. Only poll with GET.
        pageStatus.value = const PageRefreshStatus(RefreshState.failed, error: 'offline');
        _schedule(retryDelay(_failures++));
      } else {
        changed = e.status == 409;
        denied = e.status == 403;
        _end();
      }
    } on FormatException {
      if (current()) _end();
    }
    if (!_disposed) notifyListeners();
  }

  void _apply(RefreshStatus next) {
    final last = pageStatus.value;
    status = next;
    if (last == null
        ? next.state != RefreshState.idle
        : last is PageRefreshStatus ||
              (last.run, last.state, last.finishedAt) != (next.run, next.state, next.finishedAt)) {
      pageStatus.value = next;
    }
  }

  void _end() {
    offline = false;
    pageStatus.value = status = PageRefreshStatus(
      RefreshState.failed,
      error: changed
          ? 'changed'
          : denied
          ? 'denied'
          : 'failed',
      generation: status?.generation ?? 0,
    );
  }

  void _schedule(Duration delay) {
    _timer?.cancel();
    if (_visible) _timer = Timer(delay, _poll);
  }

  void _wake() {
    if (_visible && _sending == null && (offline || (status?.running ?? false))) {
      _timer?.cancel();
      unawaited(_poll());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_visible) {
      if (!(_timer?.isActive ?? false)) _wake();
    } else {
      _timer?.cancel();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    reconnected?.removeListener(_wake);
    _timer?.cancel();
    _cooldown?.cancel();
    pageStatus.dispose();
    super.dispose();
  }
}
