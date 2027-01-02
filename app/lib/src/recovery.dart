import 'dart:async';

import 'package:flutter/widgets.dart';

/// Independent of routing: an outage must not dispose the active navigator.
class Recovery extends ChangeNotifier {
  Recovery(this._probe);
  final Future<bool> Function() _probe;
  static const _delays = [3, 5, 10, 15, 30];
  Timer? _tick;
  AppLifecycleListener? _lifecycle;
  int _generation = 0, _index = 0;
  bool active = false, busy = false;
  int seconds = 0;
  bool _paused = false;

  // Only completed probes count. A slow request, concurrent failures and
  // elapsed time in the background do not establish an outage.
  bool showNotice = false;

  // A healthy REST probe does not mean the conversation socket is usable.
  final _sockets = <VoidCallback>{};
  bool get interrupted => showNotice || _sockets.isNotEmpty;

  void socketStatus(VoidCallback reconnect, {required bool offline}) {
    final changed = offline ? _sockets.add(reconnect) : _sockets.remove(reconnect);
    if (changed) notifyListeners();
  }

  void retryAll() {
    for (final connect in _sockets.toList()) {
      connect();
    }
    retry();
  }

  void start({bool immediate = false}) {
    if (active) return;
    active = true;
    showNotice = immediate;
    _paused = const {
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    }.contains(WidgetsBinding.instance.lifecycleState);
    _lifecycle = AppLifecycleListener(
      onHide: () => _paused = true,
      onResume: () {
        _paused = false;
        retry();
      },
    );
    if (immediate) {
      _schedule();
    } else if (!_paused) {
      retry();
    }
  }

  // A successful API call can shorten a long backoff, but cannot replace
  // the authenticated probe. Allow at most one early retry per timer cycle.
  bool _expedited = false;
  void received() {
    if (!showNotice || busy || _paused || _expedited) return;
    _expedited = true;
    retry();
  }

  void _schedule() {
    seconds = _delays[_index];
    if (_index < _delays.length - 1) _index++;
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_paused) return;
      if (--seconds == 0) {
        _expedited = false;
        retry();
      } else {
        notifyListeners();
      }
    });
    notifyListeners();
  }

  Future<void> retry() async {
    if (!active || busy) return;
    _tick?.cancel();
    final generation = _generation;
    busy = true;
    notifyListeners();
    var restored = false;
    try {
      restored = await _probe();
    } finally {
      if (generation == _generation) {
        busy = false;
        if (restored) {
          reset();
        } else {
          if (_index > 0) showNotice = true;
          _schedule();
        }
      }
    }
  }

  void reset({bool clearSockets = false}) {
    if (clearSockets) _sockets.clear();
    if (!active) return;
    _generation++;
    _tick?.cancel();
    _lifecycle?.dispose();
    _lifecycle = null;
    _index = seconds = 0;
    active = showNotice = busy = _paused = _expedited = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _sockets.clear();
    reset();
    super.dispose();
  }
}
