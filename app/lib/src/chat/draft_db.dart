import 'draft_db_native.dart' if (dart.library.js_interop) 'draft_db_web.dart';

/// Local to this installation/browser profile. Versions are epoch microseconds.
class DraftDb {
  DraftDb(this._namespace);

  final String _namespace;
  DraftStore? _store;
  Future<void> _pending = Future.value();
  Future<void>? _closing;

  static int get _now => DateTime.now().microsecondsSinceEpoch;
  static int get _cutoff => _now - const Duration(days: 30).inMicroseconds;

  // Drain outstanding operations before closing, even if opening is still in progress.
  Future<T> _run<T>(Future<T> Function(DraftStore) action) {
    if (_closing != null) return Future.error(StateError('DraftDb is closed'));
    final result = _pending.then((_) async {
      final store = _store ??= await DraftStore.open(_namespace);
      return action(store);
    });
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<Map<String, String>> load() => _run((store) => store.load(_cutoff));

  // Reserve the empty storage key for the namespace clear watermark. Keep null
  // values as tombstones until even a delayed write would be past the cutoff.
  Future<void> write(String key, String? json, int version) => _run((store) async {
    if (version > _cutoff) await store.write(':$key', json, version);
  });

  Future<void> clear({int? through}) {
    final version = through ?? _now;
    return _run((store) => store.clear(version));
  }

  Future<void> close() => _closing ??= _pending.then((_) => _store?.close());
}
