import 'dart:async';

enum ConnectRoute { direct, relay }

enum RouteFailure { transient, rejected, cancelled, permanent }

/// Structural match for SessionOperation. Each open must produce a fresh,
/// authenticated transport, never perform or replay a conversation operation.
typedef RouteOpen<T extends Object> = ({Future<T> done, void Function() cancel}) Function();

/// One registration and one consent lifetime. Cancel on withdrawal or unlink.
/// The owner borrows [current] and reports its loss with [disconnected].
/// Only authenticated rejection warrants clearing credentials in the owner.
final class RoutePolicy<T extends Object> {
  RoutePolicy({
    this._direct,
    RouteOpen<T>? relay,
    bool relayConsent = false,
    required this._classify,
    required this._close,
    required this._onRejected,
    this.beforePromote,
    this.onChanged,
  }) : _relay = relayConsent ? relay : null {
    if (_direct == null && _relay == null) throw ArgumentError('No permitted connection path');
  }

  final RouteOpen<T>? _direct;
  ConnectRoute get _preferred => _direct != null ? ConnectRoute.direct : ConnectRoute.relay;
  final RouteOpen<T>? _relay;
  final RouteFailure Function(Object) _classify;
  final FutureOr<void> Function(T) _close;
  final void Function() _onRejected;

  /// Validate and commit the candidate while the old connection is still usable.
  final Future<bool> Function(T session, bool Function() current)? beforePromote;
  final void Function()? onChanged;

  ({ConnectRoute route, T session})? _current;
  ({ConnectRoute route, T session})? get current => _current;
  RouteFailure? _failure;
  RouteFailure? get failure => _failure;
  bool get retryScheduled => _timer != null;

  int _generation = 0;
  int _delaySeconds = 1;
  Timer? _timer;
  void Function()? _abort;
  bool _stopped = false;
  bool _watchNetwork = false;

  /// Explicit attempt. A replacement never displaces a healthy session on failure.
  void connect() {
    if (_stopped) return;
    _watchNetwork = true;
    _delaySeconds = 1;
    _start(_preferred, alternate: _direct != null);
  }

  /// Called by the platform on a real network transition, not on a periodic tick.
  void networkChanged() {
    if (!_watchNetwork) return;
    // Relay only admits one device socket. Do not race a healthy socket or
    // cancel an in-flight dial, but wake a disconnected route from backoff.
    if (_direct == null && (_current != null || _timer == null)) return;
    connect();
  }

  void _start(ConnectRoute route, {bool alternate = true}) {
    final generation = _invalidate();
    if (generation != _generation) return;
    _failure = null;
    unawaited(_attempt(generation, route, alternate));
  }

  Future<void> _attempt(int generation, ConnectRoute route, bool alternate) async {
    final T session;
    try {
      final pending = (route == ConnectRoute.direct ? _direct! : _relay!)();
      if (generation == _generation) {
        _abort = pending.cancel;
      } else {
        Future.sync(pending.cancel).ignore();
      }
      session = await pending.done;
    } catch (error) {
      if (generation != _generation) return;
      _abort = null;
      final reason = _classify(error);
      if (generation != _generation) return;
      if (reason == RouteFailure.transient &&
          alternate &&
          _relay != null &&
          _current?.route != ConnectRoute.relay) {
        unawaited(_attempt(generation, ConnectRoute.relay, false));
      } else {
        _fail(reason, retry: !alternate || _current != null);
      }
      return;
    }
    if (generation != _generation) {
      _release(session);
      return;
    }
    _abort = null;
    final check = beforePromote;
    if (check != null) {
      bool valid = false;
      try {
        valid = await check(session, () => _generation == generation && !_stopped);
      } catch (_) {
        valid = false;
      }
      if (generation != _generation || !valid) {
        _release(session);
        if (generation == _generation) _fail(RouteFailure.transient, retry: true);
        return;
      }
    }
    final previous = _current;
    _current = (route: route, session: session);
    _delaySeconds = 1;
    if (previous != null) _release(previous.session);
    onChanged?.call();
  }

  /// Ignore callbacks from retired transports. A known-dead route, unlike a
  /// healthy route under review, must not be exposed while reconnecting.
  void disconnected(T session, Object error) {
    final active = _current;
    if (active == null || !identical(active.session, session)) return;
    final reason = _classify(error);
    _current = null;
    final generation = _invalidate();
    _release(session);
    if (generation != _generation) return;
    if (reason == RouteFailure.transient && _relay != null && _direct != null) {
      _start(
        active.route == ConnectRoute.direct ? ConnectRoute.relay : ConnectRoute.direct,
        alternate: false,
      );
      onChanged?.call();
    } else {
      _fail(reason, retry: true);
    }
  }

  void _fail(RouteFailure reason, {required bool retry}) {
    if (reason == RouteFailure.rejected || reason == RouteFailure.cancelled) {
      _stop(reason);
      return;
    }
    _failure = reason;
    _watchNetwork = reason == RouteFailure.transient;
    // No consent: an initial direct failure stops here. Only retry a lost
    // session, a replacement probe or an exhausted, consented route pair.
    if (_watchNetwork && retry) {
      _timer = Timer(
        Duration(seconds: _delaySeconds),
        () => _start(_preferred, alternate: _direct != null && _relay != null),
      );
      if (_delaySeconds < 32) _delaySeconds *= 2;
    }
    onChanged?.call();
  }

  int _invalidate() {
    final generation = ++_generation;
    _timer?.cancel();
    _timer = null;
    final abort = _abort;
    _abort = null;
    if (abort != null) Future.sync(abort).ignore();
    return generation;
  }

  void _release(T session) => Future.sync(() => _close(session)).ignore();

  /// Terminal and idempotent, even if the underlying dial ignores cancellation.
  void cancel() => _stop(RouteFailure.cancelled);

  void _stop(RouteFailure reason) {
    if (_stopped) return;
    _stopped = true;
    _watchNetwork = false;
    _failure = reason;
    final active = _current;
    _current = null;
    _invalidate();
    if (active != null) _release(active.session);
    if (reason == RouteFailure.rejected) _onRejected();
    onChanged?.call();
  }
}
