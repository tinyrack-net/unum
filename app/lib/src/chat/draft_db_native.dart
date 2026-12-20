import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

class DraftStore {
  DraftStore._(this._db, this._namespace);

  final Database _db;
  final String _namespace;

  static Future<DraftStore> open(String namespace) async {
    final dir = await getApplicationSupportDirectory();
    final db = sqlite3.open(path.join(dir.path, 'chat_drafts.sqlite3'));
    try {
      db.execute('PRAGMA busy_timeout = 1000');
      db.execute('''CREATE TABLE IF NOT EXISTS drafts (
        namespace TEXT NOT NULL, key TEXT NOT NULL, json TEXT, version INTEGER NOT NULL,
        PRIMARY KEY(namespace, key))''');
      return DraftStore._(db, namespace);
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  Future<Map<String, String>> load(int cutoff) async {
    _db.execute('DELETE FROM drafts WHERE version <= ?', [cutoff]);
    final rows = _db.select('SELECT key, json FROM drafts WHERE namespace = ? AND json IS NOT NULL', [
      _namespace,
    ]);
    return {for (final row in rows) (row['key'] as String).substring(1): row['json'] as String};
  }

  Future<void> write(String key, String? json, int version) async {
    _db.execute(
      '''INSERT INTO drafts(namespace, key, json, version)
      SELECT ?1, ?2, ?3, ?4 WHERE NOT EXISTS (
        SELECT 1 FROM drafts WHERE namespace = ?1 AND key = '' AND version >= ?4)
      ON CONFLICT(namespace, key) DO UPDATE SET json = excluded.json, version = excluded.version
      WHERE excluded.version > drafts.version''',
      [_namespace, key, json, version],
    );
  }

  Future<void> clear(int version) async {
    _db.execute('BEGIN IMMEDIATE');
    try {
      _db.execute('DELETE FROM drafts WHERE namespace = ? AND version <= ?', [_namespace, version]);
      _db.execute("INSERT OR IGNORE INTO drafts VALUES (?, '', NULL, ?)", [_namespace, version]);
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void close() => _db.close();
}
