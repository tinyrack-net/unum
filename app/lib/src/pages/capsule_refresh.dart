import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../resource_sync.dart' show retryDelay;

/// Follows one capsule revision's server-side refresh for an open view.
///
/// The server owns single flight and the minimum interval. Detaching stops
/// reading the status but never cancels the run.
class CapsuleRefresh extends ChangeNotifier with WidgetsBindingObserver {
  CapsuleRefresh({required this.api, required this.id, required this.revision, this.reconnected}) {
    WidgetsBinding.instance.addObserver(this);
    reconnected?.addListener(_wake);
  }
  final CoreApi api;
  final String id;
  final int revision;
  final Listenable? reconnected;

  RefreshStatus? status;

  /// The permission was turned off. Trying again cannot help.
  bool denied = false;

  /// The capsule changed: this view cannot refresh again.
  bool changed = false;

  /// The answer is unknown until the server can be reached again.
  bool offline = false;

  /// When the data on screen was fetched. Null when the server never said.
  /// The time of a failed attempt is never the time of the data.
  DateTime? dataAt;

  /// State changes for the page. Repeated reads of one state do not notify.
  final pageStatus = ValueNotifier<RefreshStatus?>(null);

  static const _steps = [1, 1, 2, 2, 3, 5];
  static const _pagePause = Duration(seconds: 10);

  Timer? _timer, _cooldown;
  Future<void>? _sending;
  int _request = 0, _polls = 0, _failures = 0;
  bool _attached = false, _opened = false, _disposed = false, _resend = false, _polling = false;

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
    // The page may already have asked while its scripts were loading.
    if (!busy) unawaited(_send(force: false));
  }

  /// A person asked for new data.
  Future<void> force() async {
    if (_disposed || changed) return;
    // The unforced request may answer that the last result is recent enough.
    await _sending;
    if (_disposed || busy) return;
    await _send(force: true);
  }

  /// The page asked. A script must not run the owner's sign-in in a loop.
  Future<RefreshStatus> forceFromPage() async {
    await _sending;
    if (_disposed) return const RefreshStatus(RefreshState.idle);
    if (_cooldown == null && !busy && !changed) {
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
    _resend = false;
    _polls = 0;
    if (force) _failures = 0;
    final request = ++_request;
    denied = false;
    // Let callers register the pending request before announcing it.
    await Future<void>.value();
    if (_disposed) return;
    notifyListeners();
    await _read(
      request,
      () => api.refreshCapsule(id, revision: revision, force: force),
      resend: !force,
    );
  }

  Future<void> _poll() async {
    if (!_visible || _sending != null || _polling) return;
    // The server joins or skips a repeated unforced request.
    if (_resend) return _send(force: false);
    final request = ++_request;
    _polling = true;
    await _read(request, () => api.capsuleRefreshStatus(id, revision));
    _polling = false;
    // Hidden or reconnected while that read was pending.
    if (!(_timer?.isActive ?? false)) _wake();
  }

  Future<void> _read(int request, Future<RefreshStatus> Function() call, {bool resend = false}) async {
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
        _resend = resend;
        _schedule(retryDelay(_failures++));
      } else {
        changed = e.status == 409;
        denied = e.status == 403;
        _end(switch (e.status) {
          403 => currentMessages.capsuleRefreshDenied,
          409 => currentMessages.capsuleChanged,
          _ => e.message,
        });
      }
    } on FormatException {
      if (current()) _end(currentMessages.errorResponse);
    }
    if (!_disposed) notifyListeners();
  }

  void _apply(RefreshStatus next) {
    final last = pageStatus.value;
    final known = next.lastSuccessAt ?? (next.state == RefreshState.succeeded ? next.finishedAt : null);
    if (known != null) dataAt = DateTime.fromMillisecondsSinceEpoch(known);
    status = next;
    if (last == null
        ? next.state != RefreshState.idle
        : (last.run, last.state, last.finishedAt) != (next.run, next.state, next.finishedAt)) {
      pageStatus.value = next;
    }
  }

  void _end(String message) {
    offline = false;
    pageStatus.value = status = RefreshStatus(
      RefreshState.failed,
      message: message,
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
