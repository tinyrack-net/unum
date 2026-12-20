import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Local to this installation (or browser origin), not a server preference.
class AlertPreferences extends ChangeNotifier {
  static const minimumOptions = [0, 5, 10, 30, 60];
  static bool get _defaultEnabled =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows || defaultTargetPlatform == TargetPlatform.linux);

  SharedPreferences? _store;
  bool _disposed = false;

  bool get enabled => _store?.getBool('alerts.enabled') ?? _defaultEnabled;
  bool get completed => _store?.getBool('alerts.completed') ?? true;
  bool get waiting => _store?.getBool('alerts.waiting') ?? true;
  bool get failed => _store?.getBool('alerts.failed') ?? true;
  bool get showTitle => _store?.getBool('alerts.showTitle') ?? true;
  int get minimumSeconds {
    final seconds = _store?.getInt('alerts.minimumSeconds');
    return seconds != null && minimumOptions.contains(seconds) ? seconds : 10;
  }

  Future<void> load() async {
    _store = await SharedPreferences.getInstance();
    if (!_disposed) notifyListeners();
  }

  Future<void> setEnabled(bool value) => _set('enabled', value);
  Future<void> setCompleted(bool value) => _set('completed', value);
  Future<void> setWaiting(bool value) => _set('waiting', value);
  Future<void> setFailed(bool value) => _set('failed', value);
  Future<void> setShowTitle(bool value) => _set('showTitle', value);
  Future<void> setMinimumSeconds(int value) {
    if (!minimumOptions.contains(value)) throw ArgumentError.value(value);
    return _set('minimumSeconds', value);
  }

  Future<void> _set(String name, Object value) async {
    final store = _store ??= await SharedPreferences.getInstance();
    final key = 'alerts.$name';
    // SharedPreferences updates its local cache synchronously.
    final result = value is bool ? store.setBool(key, value) : store.setInt(key, value as int);
    if (!_disposed) notifyListeners();
    if (!await result) throw StateError('Could not save $key');
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
