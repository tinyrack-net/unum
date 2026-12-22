import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Locates the local MCP settings file of a pairing. envd owns the content;
/// any paired client edits it through the server. A new pairing never
/// inherits commands.
class McpStore {
  McpStore(this.directory);
  final Directory directory;

  String _digest(String input) => sha256.convert(utf8.encode(input)).toString();
  String _base(String token) => p.join(directory.path, _digest('unum-local-mcp:$token'));

  /// Settings path passed to envd. Upgrades the former split layout (and the
  /// pre-release preference value in [legacy]) once, keeping the cached catalog
  /// only when it was written for the same settings.
  Future<String> prepare(String token, {String? legacy}) async {
    final base = _base(token);
    final settings = File('$base.json');
    await directory.create(recursive: true);
    await _restrict(directory.path, '700');
    final catalog = File('$base.catalog.json');
    if (settings.existsSync()) {
      final raw = settings.readAsStringSync();
      final doc = jsonDecode(raw) as Map;
      if (!doc.containsKey('cachedTools') && catalog.existsSync()) {
        final cache = jsonDecode(catalog.readAsStringSync()) as Map;
        if (cache['revision'] == _digest(raw)) {
          await _replace(settings.path, jsonEncode({...doc, 'cachedTools': cache['tools']}));
        }
      }
    } else if (legacy != null) {
      await _replace(settings.path, legacy);
    }
    if (catalog.existsSync()) await catalog.delete();
    return settings.path;
  }

  Future<void> _replace(String name, String value) async {
    final temp = await directory.createTemp('.save-');
    try {
      final file = await File(p.join(temp.path, 'settings')).create(exclusive: true);
      await _restrict(file.path, '600');
      await file.writeAsString(value, flush: true);
      await file.rename(name);
    } finally {
      await temp.delete(recursive: true);
    }
  }

  Future<void> _restrict(String path, String mode) async {
    // Windows inherits the user's application support directory ACL.
    if (!Platform.isWindows && (await Process.run('/bin/chmod', [mode, path])).exitCode != 0) {
      throw const FileSystemException('Cannot secure local MCP settings');
    }
  }
}
