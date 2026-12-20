import 'package:idb_shim/idb_client_native.dart';

class DraftStore {
  DraftStore._(this._db, this._namespace);

  final Database _db;
  final String _namespace;

  static Future<DraftStore> open(String namespace) async {
    final db = await idbFactoryWeb.open(
      'unum_chat_drafts',
      version: 1,
      onUpgradeNeeded: (event) {
        event.database.createObjectStore('drafts', keyPath: ['namespace', 'key'])
          ..createIndex('namespace', 'namespace')
          ..createIndex('version', 'version');
      },
    );
    return DraftStore._(db, namespace);
  }

  // IndexedDB serializes read/write transactions across tabs. Do not split
  // the version check and put into separate transactions.
  Future<T> _transaction<T>(Future<T> Function(ObjectStore) action) async {
    final tx = _db.transaction('drafts', idbModeReadWrite);
    final result = await action(tx.objectStore('drafts'));
    await tx.completed;
    return result;
  }

  Future<Map<String, String>> load(int cutoff) => _transaction((store) async {
    final expired = await store.index('version').getAllKeys(KeyRange.upperBound(cutoff));
    await Future.wait(expired.map(store.delete));
    final rows = await store.index('namespace').getAll(_namespace);
    return {
      for (final row in rows.cast<Map>())
        if (row['json'] != null) (row['key'] as String).substring(1): row['json'] as String,
    };
  });

  Future<void> write(String key, String? json, int version) => _transaction((store) async {
    for (final candidate in ['', key]) {
      final row = await store.getObject([_namespace, candidate]) as Map?;
      if (row != null && (row['version'] as int) >= version) return;
    }
    await store.put({'namespace': _namespace, 'key': key, 'version': version, 'json': json});
  });

  Future<void> clear(int version) => _transaction((store) async {
    final rows = await store.index('namespace').getAll(_namespace);
    for (final row in rows.cast<Map>()) {
      if ((row['version'] as int) <= version) {
        await store.delete([_namespace, row['key']]);
      } else if (row['key'] == '') {
        return;
      }
    }
    await store.put({'namespace': _namespace, 'key': '', 'version': version});
  });

  void close() => _db.close();
}
