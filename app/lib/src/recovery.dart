import 'dart:async';

import 'package:flutter/widgets.dart';

/// Independent of routing: an outage must not dispose the active navigator.
class Recovery extends ChangeNotifier {
  Recovery(this._probe);
  final Future<bool> Function() _probe;
  static const _delays = [3, 5, 10, 15, 30];
  Timer? _tick, _grace;
  AppLifecycleListener? _lifecycle;
  int _generation = 0, _index = 0;
  bool active = false, blocked = false, busy = false;
  int seconds = 0;
  bool _paused = false;

  void start({bool immediate = false}) {
    if (active) return;
    active = true;
    blocked = immediate;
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
    if (!immediate) {
      _grace = Timer(const Duration(seconds: 10), () {
        blocked = true;
        notifyListeners();
      });
      if (!_paused) retry();
    } else {
      _schedule();
    }
  }

  void _schedule() {
    seconds = _delays[_index];
    if (_index < _delays.length - 1) _index++;
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_paused) return;
      if (--seconds == 0) {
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
          _schedule();
        }
      }
    }
  }

  void reset() {
    if (!active) return;
    _generation++;
    _tick?.cancel();
    _grace?.cancel();
    _lifecycle?.dispose();
    _lifecycle = null;
    _index = seconds = 0;
    active = blocked = busy = _paused = false;
    notifyListeners();
  }

  @override
  void dispose() {
    reset();
    super.dispose();
  }
}
